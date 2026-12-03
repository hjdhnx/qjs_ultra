import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'js_engine.dart';
import 'qjs_bindings.dart';

/// 由 Dart 实现的宿主函数句柄（尚未绑定到 JS 值）。
///
/// `registeredFunctionFor` 返回它；在编组进 JS 对象时由
/// [_dartToJs] 转成真正的 JS 函数值。
class _HostFunctionHandle {
  _HostFunctionHandle(this.id);
  final int id;
}

/// 一个已 dup 保活的 JS 函数值引用。
///
/// 从 JS 传到 Dart 的函数（如 `options.complete` 回调）都包装成它；
/// 由引擎统一持有生命周期，引擎 dispose 时一并释放。
class JsFunctionRef {
  JsFunctionRef._(this._engine, this._slot);
  final QuickjsEngine _engine;
  final Pointer<QjsValue> _slot;
  bool _closed = false;

  Pointer<QjsValue> get slot => _slot;

  void close() {
    if (_closed) return;
    _closed = true;
    _engine._bridge
      ..freeValue(_engine._ctxPointer, _slot)
      ..freeSlot(_slot);
  }
}

/// 自建 dart:ffi 的 QuickJS 引擎实现（quickjs-ng 2026-06-04）。
///
/// 原生侧由 `native/quickjs_bridge.c` 提供稳定 ABI：
/// 所有 JSValue 走堆指针，Dart 回调全部 void 签名，
/// 宿主函数异常转成 JS Error（JS 侧可 try/catch）。
class QuickjsEngine implements JsEngine {
  QuickjsEngine._(this._bridge, this._config) {
    _rt = _bridge.newRuntime();
    if (_rt == nullptr) throw StateError('JS_NewRuntime 失败');
    // 中断/超时处理器 + 未处理 rejection 管道（ctl 由 C 层 qjs_free_runtime
    // 自动回收，无需 Dart 侧清理）
    _bridge.installRuntimeCtl(_rt);
    if (_config.memoryLimit > 0) {
      _bridge.setMemoryLimit(_rt, _config.memoryLimit);
    }
    if (_config.gcThreshold != null && _config.gcThreshold! > 0) {
      _bridge.setGcThreshold(_rt, _config.gcThreshold!);
    }
    if (_config.stackSize > 0) {
      _bridge.setMaxStackSize(_rt, _config.stackSize);
    }

    _hostCallCb = NativeCallable<
        Void Function(Int32, Pointer<Void>, Int32, Pointer<QjsValue>,
            Pointer<QjsValue>)>.isolateLocal(_hostCallImpl);
    _moduleLoadCb = NativeCallable<
        Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Pointer<Uint8>>,
            Pointer<Int32>)>.isolateLocal(_moduleLoadImpl, exceptionalReturn: 0);
    _normalizeCb = NativeCallable<
        Int32 Function(Pointer<Utf8>, Pointer<Utf8>,
            Pointer<Pointer<Utf8>>)>.isolateLocal(_normalizeImpl,
        exceptionalReturn: 0);
    // 先建 ctx 再注册回调（per-context 注册，2026-09-20 ABI：根治
    // 「新引擎覆盖旧引擎回调 → 旧 native 线程回调命中新 isolate 闭包 →
    // SIGABRT Cannot invoke native callback from a different isolate」）
    _ctxPointer = _bridge.newContext(_rt);
    if (_ctxPointer == nullptr) throw StateError('JS_NewContext 失败');
    _bridge.setCallbacks(
      _ctxPointer,
      _hostCallCb!.nativeFunction.cast(),
      _moduleLoadCb!.nativeFunction.cast(),
      _normalizeCb!.nativeFunction.cast(),
    );

    _bridge.installModuleLoader(_rt);
  }

  final QjsBridge _bridge;
  final JsEngineConfig _config;
  late final Pointer<Void> _rt;
  late final Pointer<Void> _ctxPointer;

  /// 当前是否处于墙钟截止期内（_runGuarded 设置）。用于把引擎的
  /// "interrupted" 异常归类为 timeout。
  bool _deadlineActive = false;

  NativeCallable<
          Void Function(Int32, Pointer<Void>, Int32, Pointer<QjsValue>,
              Pointer<QjsValue>)>?
      _hostCallCb;
  NativeCallable<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Pointer<Uint8>>,
              Pointer<Int32>)>?
      _moduleLoadCb;
  NativeCallable<
          Int32 Function(
              Pointer<Utf8>, Pointer<Utf8>, Pointer<Pointer<Utf8>>)>?
      _normalizeCb;

  final _hostFunctions = <int, JsHostFunction>{};
  var _nextHostId = 1;

  /// 打开的 JS 函数引用，dispose 时统一释放。
  final _openFunctionRefs = <JsFunctionRef>{};

  JsModuleLoader? _moduleLoader;
  void Function(String)? _consoleSink;
  var _disposed = false;

  @override
  String get implementationName => 'quickjs-ffi';

  @override
  bool get isDisposed => _disposed;

  /// 工厂入口。注册到 [JsEngine.registerFactory] 使用。
  static JsEngineFactory factory({String? libPath}) =>
      _QuickjsFactory(libPath);

  static QuickjsEngine createWith(JsEngineConfig config, {String? libPath}) =>
      QuickjsEngine._(QjsBridge.open(path: libPath), config);

  /// JSRuntime 地址（跨 isolate 中断用）。
  ///
  /// 消费方把 worker isolate 里的句柄上报给主 isolate，主侧经
  /// [requestInterruptAt] 在任意线程置中断旗——同步执行期间
  /// `Isolate.kill(immediate)` 会因栈上压着 quickjs C 帧而 SIGABRT，
  /// 必须先让 JS 自己在下个检查点退出（2026-10-15 真机实锤）。
  int get interruptHandle => _rt.address;

  /// 跨 isolate 中断执行中的 JS（可在任意 isolate 调用，只做原子写）。
  ///
  /// [handle] 为 worker 上报的 [interruptHandle]；引擎已释放后调用是
  /// use-after-free——调用方必须保证 worker 未退出。
  static void requestInterruptAt(int handle, {String? libPath}) {
    if (handle == 0) return;
    QjsBridge.open(path: libPath)
        .requestInterrupt(Pointer<Void>.fromAddress(handle));
  }

  // ---------- JsEngine ----------

  @override
  Object? evaluate(String script, {String? fileName}) {
    _checkDisposed();
    return _eval(script, fileName ?? 'script.js', QjsEvalFlags.global);
  }

  @override
  Object? evaluateModule(String script, {String? fileName}) {
    _checkDisposed();
    return _eval(script, fileName ?? 'module.js', QjsEvalFlags.module);
  }

  /// 计算 UTF-8 编码后的字节长度（C 桥按字节读取字符串）。
  static int _utf8Len(String s) => utf8.encode(s).length;

  Object? _eval(String script, String fileName, int flags) => _runGuarded(() {
        final scriptPtr = script.toNativeUtf8();
        final namePtr = fileName.toNativeUtf8();
        final out = _newSlot();
        try {
          final rc = _bridge.eval(
            _ctxPointer,
            scriptPtr,
            _utf8Len(script),
            namePtr,
            flags,
            out,
          );
          if (rc != 0) throw _takeException();
          final result = _resolveResult(out);
          _drainJobs();
          return result;
        } finally {
          // rejected promise 会从 _resolveResult 抛出——free 必须在 finally，
          // 否则 promise 对象引用泄漏
          _bridge.freeValue(_ctxPointer, out);
          _bridge.freeSlot(out);
          malloc
            ..free(scriptPtr)
            ..free(namePtr);
        }
      });

  /// 单次同步 JS 执行段的墙钟截止期（同步宿主适配版）：
  /// Dart 侧 Timer 在同步 eval 期间不会触发，超时必须由 C 侧中断处理器
  /// 查墙钟。离开作用域即清除。
  ///
  /// 2026-10-26（L2）语义收敛：deadline 的粒度是**同步执行段**而不是
  /// 一次顶层调用。旧实现把它挂在 `_runGuardedAsync` 的 async body 上，
  /// body 在 `await _waitForActivity()` 挂起期间 deadline 保持激活——
  /// 到期后会打断**其他调用方**正在执行的 JS；并发调用方还互相覆盖/
  /// 提前清除（B 退出清掉 A 的截止期，A 失去保护；A 的到期截止期
  /// 打断无辜的 B）。收敛后「单段同步 JS ≤ timeoutMs」，整条异步链
  /// 的墙钟交还给宿主（DaoBox 解析预算等由 await 的组织方控制）。
  T _runGuarded<T>(T Function() body) {
    final timeout = _config.timeoutMs;
    final useDeadline = timeout != null && timeout > 0;
    if (useDeadline) {
      _deadlineActive = true;
      _bridge.setDeadline(
          _rt, DateTime.now().millisecondsSinceEpoch + timeout);
    }
    try {
      return body();
    } finally {
      if (useDeadline) {
        _deadlineActive = false;
        _bridge.setDeadline(_rt, 0);
      }
    }
  }

  /// 求值结果统一出口（async eval 语义的同步泵版）：
  /// 结果是 promise 时泵微任务直至 settle 并取 settle 值；rejected 抛
  /// [JsEvalException]；队空仍 pending（在等宿主异步，本契约不支持）时
  /// 返回 null——promise 无 JSON-like Dart 表示。
  Object? _resolveResult(Pointer<QjsValue> slot) {
    var state = _bridge.getPromiseState(_ctxPointer, slot);
    if (state < 0) return _jsToDart(slot, _Conv());
    while (state == 0) {
      final rc = _bridge.executePendingJob(_rt);
      if (rc < 0) throw _takeException();
      if (rc == 0) break;
      state = _bridge.getPromiseState(_ctxPointer, slot);
    }
    if (state == 0) return null;
    final result = _newSlot();
    try {
      _bridge.getPromiseResult(_ctxPointer, slot, result);
      if (state == 2) throw _exceptionFromValue(result);
      return _jsToDart(result, _Conv());
    } finally {
      _bridge.freeValue(_ctxPointer, result);
      _bridge.freeSlot(result);
    }
  }

  @override
  Uint8List compileModule(String source, {String? fileName}) {
    _checkDisposed();
    return _compile(source, fileName ?? 'module.js', true);
  }

  Uint8List _compile(String source, String fileName, bool isModule) =>
      _runGuarded(() {
        final srcPtr = source.toNativeUtf8();
        final namePtr = fileName.toNativeUtf8();
        final bufPtr = malloc<Pointer<Uint8>>();
        final lenPtr = malloc<Int32>();
        try {
          final rc = _bridge.compile(
            _ctxPointer,
            srcPtr,
            _utf8Len(source),
            namePtr,
            isModule ? 1 : 0,
            bufPtr,
            lenPtr,
          );
          if (rc != 0) {
            throw _takeException();
          }
          final bytes = copyNativeBuffer(bufPtr.value, lenPtr.value);
          _bridge.freeBuffer(bufPtr.value.cast());
          return bytes;
        } finally {
          malloc
            ..free(srcPtr)
            ..free(namePtr)
            ..free(bufPtr)
            ..free(lenPtr);
        }
      });

  @override
  Object? executeBytecode(Uint8List bytecode, {String? fileName}) {
    _checkDisposed();
    return _runGuarded(() {
      final buf = malloc<Uint8>(bytecode.length);
      buf.asTypedList(bytecode.length).setAll(0, bytecode);
      final out = _newSlot();
      try {
        final rc = _bridge.evalBytecode(_ctxPointer, buf, bytecode.length, out);
        if (rc != 0) {
          throw _takeException();
        }
        final result = _resolveResult(out);
        _drainJobs();
        return result;
      } finally {
        _bridge.freeValue(_ctxPointer, out);
        _bridge.freeSlot(out);
        malloc.free(buf);
      }
    });
  }

  @override
  void setModuleLoader(JsModuleLoader? loader) => _moduleLoader = loader;

  @override
  void registerFunction(String name, JsHostFunction fn) {
    _checkDisposed();
    final id = _nextHostId++;
    _hostFunctions[id] = fn;
    final namePtr = name.toNativeUtf8();
    try {
      final rc = _bridge.registerFunction(_ctxPointer, namePtr, id);
      if (rc != 0) {
        _hostFunctions.remove(id);
        throw StateError('注册宿主函数 $name 失败');
      }
    } finally {
      malloc.free(namePtr);
    }
  }

  @override
  Object? registeredFunctionFor(JsHostFunction fn) {
    _checkDisposed();
    final handle = _HostFunctionHandle(_nextHostId++);
    _hostFunctions[handle.id] = fn;
    return handle;
  }

  @override
  void setConsoleSink(void Function(String message)? sink) {
    _consoleSink = sink;
    if (sink == null || _consoleInstalled) return;
    _consoleInstalled = true;
    // 对齐 Java 版 QuickJSContext.setConsole()：引擎内置 console 对象，
    // 无需全量注册各方法，只在其上注册一个 stdout(level, message) 回调，
    // 由内置 console 把各方法（log/info/warn/error/debug...）格式化后转发到 Dart 层。
    final stdoutFn = registeredFunctionFor(
      (args) {
        if (args.length >= 2) {
          final level = args[0]?.toString() ?? 'log';
          final message = args[1]?.toString() ?? '';
          // console 是日志面：sink 实现方抛出的任何异常就地吞掉——
          // 吞不掉会把异常沿 hostCall 的 exception 返回值炸掉 JS 的
          // console.log 调用点（源脚本普遍不 catch console），日志缺陷
          // 不应该升级成整次求值失败（2026-10-15 unwind 排查配套加固）
          void emit(String line) {
            try {
              _consoleSink?.call(line);
            } catch (_) {}
          }

          switch (level) {
            case 'info':
              emit('[info] $message');
            case 'warn':
              emit('[warn] $message');
            case 'error':
              emit('[error] $message');
            default: // log / debug 及未知等级一律走 log
              emit('[log] $message');
          }
        }
        return null;
      },
    );
    final v = _newSlot();
    try {
      _dartToJs(stdoutFn, v);
      final global = _newSlot();
      final consoleObj = _newSlot();
      try {
        _bridge.getGlobal(_ctxPointer, global);
        final namePtr = 'console'.toNativeUtf8();
        final stdoutPtr = 'stdout'.toNativeUtf8();
        try {
          _bridge.getProp(_ctxPointer, global, namePtr, consoleObj);
          _bridge.setProp(_ctxPointer, consoleObj, stdoutPtr, v);
        } finally {
          malloc
            ..free(namePtr)
            ..free(stdoutPtr);
        }
        _bridge.freeValue(_ctxPointer, global);
        _bridge.freeValue(_ctxPointer, consoleObj);
      } finally {
        _bridge
          ..freeSlot(global)
          ..freeSlot(consoleObj);
      }
    } finally {
      _bridge.freeSlot(v);
    }
  }

  bool _consoleInstalled = false;

  @override
  Object? getGlobalProperty(String name) {
    _checkDisposed();
    final global = _newSlot();
    final value = _newSlot();
    try {
      _bridge.getGlobal(_ctxPointer, global);
      final namePtr = name.toNativeUtf8();
      try {
        _bridge.getProp(_ctxPointer, global, namePtr, value);
      } finally {
        malloc.free(namePtr);
      }
      final result = _jsToDart(value, _Conv());
      _bridge.freeValue(_ctxPointer, value);
      _bridge.freeValue(_ctxPointer, global);
      return result;
    } finally {
      _bridge.freeSlot(value);
      _bridge.freeSlot(global);
    }
  }

  @override
  void setGlobalProperty(String name, Object? value) {
    _checkDisposed();
    final v = _newSlot();
    try {
      _dartToJs(value, v);
      final global = _newSlot();
      _bridge.getGlobal(_ctxPointer, global);
      final namePtr = name.toNativeUtf8();
      try {
        _bridge.setProp(_ctxPointer, global, namePtr, v);
      } finally {
        malloc.free(namePtr);
      }
      _bridge.freeValue(_ctxPointer, global);
      _bridge.freeSlot(global);
    } finally {
      _bridge.freeSlot(v);
    }
  }

  @override
  Object? callFunction(Object? fn, List<Object?> args) {
    _checkDisposed();
    switch (fn) {
      case JsFunctionRef ref:
        return _callSlot(ref.slot, args);
      case String name:
        final target = getGlobalProperty(name);
        if (target is JsFunctionRef) {
          try {
            return _callSlot(target.slot, args);
          } finally {
            target.close();
            _openFunctionRefs.remove(target);
          }
        }
        throw StateError('全局属性 $name 不是函数');
      default:
        throw StateError('callFunction 只接受 JsFunctionRef 或全局函数名');
    }
  }

  /// 同步调用 JS 函数，返回**结果槽**（调用方负责 freeValue/freeSlot）。
  /// rc != 0 时抛结构化异常。供 [_callSlot] / [_callSlotAsync] 复用。
  Pointer<QjsValue> _callRaw(Pointer<QjsValue> funcSlot, List<Object?> args) {
    // 每次进 FFI 执行 JS 前刷新栈基线（比 _runGuardedAsync 入口更细：
    // await 恢复后 isolate 可能已迁移到另一 OS 线程，入口级刷新覆盖不到
    // 续跑段——drpy3 worker 真机 stack overflow 随机残留的根因）。
    // 旧 so 无此导出时 updateStackTop 为 null（降级不刷新）。
    final refresh = _bridge.updateStackTop;
    if (refresh != null) refresh(_rt);
    // 同步 JS 执行段自带截止期（L2 修复，语义见 _runGuarded 注释）
    return _runGuarded(() {
      final argv = calloc<QjsValue>(args.isEmpty ? 1 : args.length);
      var out = Pointer<QjsValue>.fromAddress(0);
      try {
        for (var i = 0; i < args.length; i++) {
          _dartToJs(args[i], argv + i);
        }
        out = _newSlot();
        final rc = _bridge.call(
          _ctxPointer,
          funcSlot,
          nullptr,
          args.length,
          argv,
          out,
        );
        if (rc != 0) {
          _bridge.freeSlot(out);
          out = Pointer<QjsValue>.fromAddress(0);
          throw _takeException();
        }
        final result = out;
        out = Pointer<QjsValue>.fromAddress(0);
        return result;
      } finally {
        if (out.address != 0) _bridge.freeSlot(out);
        for (var i = 0; i < args.length; i++) {
          _bridge.freeValue(_ctxPointer, argv + i);
        }
        malloc.free(argv);
      }
    });
  }

  Object? _callSlot(Pointer<QjsValue> funcSlot, List<Object?> args) =>
      _runGuarded(() {
        final out = _callRaw(funcSlot, args);
        try {
          final result = _resolveResult(out);
          _drainJobs();
          return result;
        } finally {
          _bridge.freeValue(_ctxPointer, out);
          _bridge.freeSlot(out);
        }
      });

  @override
  Object? parseJson(String json) {
    _checkDisposed();
    final ptr = json.toNativeUtf8();
    final out = _newSlot();
    try {
      final rc = _bridge.parseJson(_ctxPointer, ptr, _utf8Len(json), out);
      if (rc != 0) {
        throw _takeException();
      }
      final result = _jsToDart(out, _Conv());
      _bridge.freeValue(_ctxPointer, out);
      return result;
    } finally {
      malloc.free(ptr);
      _bridge.freeSlot(out);
    }
  }

  @override
  String stringify(Object? value) {
    _checkDisposed();
    return _runGuarded(() {
      final slot = _newSlot();
      try {
        _dartToJs(value, slot);
        final outPtr = malloc<Pointer<Utf8>>();
        final lenPtr = malloc<Int32>();
        try {
          final rc = _bridge.stringify(_ctxPointer, slot, outPtr, lenPtr);
          if (rc != 0) {
            throw _takeException();
          }
          final s = outPtr.value.toDartString();
          _bridge.freeBuffer(outPtr.value.cast());
          return s;
        } finally {
          malloc
            ..free(outPtr)
            ..free(lenPtr);
          _bridge.freeValue(_ctxPointer, slot);
        }
      } finally {
        _bridge.freeSlot(slot);
      }
    });
  }

  @override
  bool executePendingJobs() {
    _checkDisposed();
    return _runGuarded(() {
      for (;;) {
        final rc = _bridge.executePendingJob(_rt);
        if (rc == 0) return true; // 队列已空
        if (rc < 0) throw _takeException(); // job 内异常必须浮出，吞掉会让
        // 失败表现为「静默不执行」（对齐 _drainJobs 的契约）
      }
    });
  }

  /// 排空微任务队列。job 内抛出的 JS 异常不能吞掉，
  /// 否则模块顶层求值失败会表现为"静默不执行"。
  void _drainJobs() {
    _runGuarded(() {
      for (;;) {
        final rc = _bridge.executePendingJob(_rt);
        if (rc == 0) return;
        if (rc < 0) throw _takeException();
      }
    });
  }

  /// 排空后台未处理 promise rejection 队列（C 侧 rejection tracker
  /// 收集）。这是 QuickjsEngine 的具体能力，
  /// 不在 [JsEngine] 抽象里。返回格式化文本与队满（32 条）累计丢弃数。
  ///
  /// 队列语义是「**曾**处于未处理状态」的 rejection：被 Dart 侧
  /// `_resolveResult` 转成异常抛出的 rejected promise，入队记录同样保留
  /// （本层同步模型不做身份撤单/checkpoint 差集——无重放问题，
  /// 诊断场景下宁多勿丢）。
  ({List<String> errors, int dropped}) drainUnhandledRejections() {
    _checkDisposed();
    final errors = <String>[];
    final out = malloc<Pointer<Utf8>>();
    final dropped = malloc<Uint64>();
    try {
      while (_bridge.pollRejection(_rt, out, dropped) == 1) {
        final text = _optNativeText(out.value);
        if (text != null) errors.add(text);
      }
      return (errors: errors, dropped: dropped.value);
    } finally {
      malloc
        ..free(out)
        ..free(dropped);
    }
  }

  // ---------- 异步桥（同步宿主移植） ----------
  //
  // JS 语义：`const r = await fn(args...)`。宿主函数被 JS 调用时同步创建
  // pending promise 返回（JS await 让出，引擎不被阻塞），Dart 侧 Future
  // 完成后经 qjs_settle_pending 唤醒并泵微任务推进 await 链。in-flight
  // 调用期间 evaluateAsync/callAsync 的前台泵循环挂起等待（前台等待
  // + 后台兜底两层模型的单 isolate 版）。

  final _asyncInFlight = <int>{};
  Completer<void>? _activitySignal;
  final _backgroundErrors = <String>[];
  bool _pumping = false;
  var _nextTimerId = 1;
  final _timers = <int, Timer>{};
  final _intervals = <int, Timer>{};

  /// 前台调用串行化闸门（L2 修复，2026-10-26）。
  ///
  /// callAsync/evaluateAsync 的前台泵（`_resolveResultAsync` 的
  /// 「泵微任务 → 查 promise 态 → 等 in-flight」循环）共享同一个
  /// job 队列与 in-flight 集合：泵不区分 job 归属（A 会把 B 的链推进）、
  /// job 异常归属错乱、唤醒信号跨等待者共享。多前台泵交错的窗口是
  /// DaoBox L2（webview 会话活跃时异步链偶发不落定，引擎事件全停）
  /// 的复现条件。串行化后同一时刻只有一个前台泵在循环里，其余调用
  /// 排队——settle 段（`_runAsyncBridge`）不经此闸门，await 链照常
  /// 推进；单个调用挂死只堵队列（与串行语义一致），不再把并发窗口
  /// 放大成全局态污染。
  Future<void>? _foregroundGate;

  Future<T> _serialized<T>(Future<T> Function() body) {
    final prev = _foregroundGate ?? Future<void>.value();
    final c = Completer<void>();
    _foregroundGate = c.future;
    // prev 吞异常（前一个调用失败不能断闸门链）
    return prev
        .catchError((_) {})
        .then((_) => body())
        .whenComplete(c.complete);
  }

  /// 注册异步宿主函数为 JS 全局函数。返回值走 JSON-like 契约
  /// （Map/List/String/num/bool/null/Uint8List/DateTime）。
  void registerAsyncFunction(
      String name, Future<Object?> Function(List<Object?> args) fn) {
    registerFunction(name, (args) {
      final promise = _newSlot();
      final idPtr = malloc<Int32>();
      try {
        final rc = _bridge.newPendingPromise(_ctxPointer, promise, idPtr);
        if (rc != 0) throw _takeException();
        final pid = idPtr.value;
        _asyncInFlight.add(pid);
        unawaited(_runAsyncBridge(fn, pid, args));
        return _PendingPromiseHandle(promise);
      } finally {
        malloc.free(idPtr);
      }
    });
  }

  Future<void> _runAsyncBridge(
      Future<Object?> Function(List<Object?> args) fn, int pid,
      List<Object?> args) async {
    var ok = 1;
    final value = _newSlot();
    try {
      try {
        _dartToJs(await fn(args), value);
      } catch (e) {
        ok = 0;
        final msgPtr = e.toString().toNativeUtf8();
        try {
          _bridge.newString(_ctxPointer, msgPtr, _utf8Len(e.toString()), value);
        } finally {
          malloc.free(msgPtr);
        }
      }
      if (_bridge.settlePending(_ctxPointer, pid, ok, value) != 0) {
        // 表已清（engine 已 dispose）：引用自释放，静默收场
        _bridge.freeValue(_ctxPointer, value);
      }
    } catch (e) {
      // settle 段自身抛出的异常（FFI 层错误）就地吞掉：**绝不能让它跳过
      // finally 里的 in-flight 清理**——pid 残留会让所有前台泵判定
      // 「还有活动在途」而永久挂起（DaoBox L2「引擎事件全停」的形状）。
      _backgroundErrors.add('bridge: $e');
    } finally {
      _bridge.freeSlot(value);
      _pumpUntilIdle(); // settle 后泵微任务，推进 JS await 链
      _asyncInFlight.remove(pid);
      _signalActivity();
    }
  }

  /// 后台泵：job 异常吞进 [drainBackgroundErrors]（无前台调用方可抛）。
  /// 重入保护：泵中触发的新 job 由外层循环继续消费（单 isolate 无并发）。
  void _pumpUntilIdle() {
    if (_pumping) return;
    _pumping = true;
    try {
      _runGuarded(() {
        for (;;) {
          // 栈基线刷新（isolate 线程迁移）：本泵是异步桥的续跑主通道
          // （bridge settle 后推进 JS await 链）——settle 可能发生在迁移后
          // 的线程，旧基线在新线程上随机误判 stack overflow（drpy3 worker
          // 真机实锤，home/category 随机红）。每轮以当前线程重算。
          final refresh = _bridge.updateStackTop;
          if (refresh != null) refresh(_rt);
          final rc = _bridge.executePendingJob(_rt);
          if (rc == 0) return;
          if (rc < 0) _backgroundErrors.add(_takeException().toString());
        }
      });
    } finally {
      _pumping = false;
    }
  }

  Future<void> _waitForActivity() =>
      (_activitySignal ??= Completer<void>()).future;

  /// 正在 `_waitForActivity()` 挂起的执行链数量。
  ///
  /// 前台链（evaluateAsync/callAsync）等待期间不执行任何 JS，但持有
  /// [_foregroundGate]；若 timer 回调仍走 callAsync 抢闸门，就会与「等
  /// timer 回调 settle 的 promise」互相等待 → 死锁。挂起计数 > 0 时，
  /// timer 回调直接执行（见 [_callTimerFn]），这是安全的：Dart Timer
  /// 只会在 isolate 空闲（没有同步 JS 在跑）时触发。
  int _activityWaiters = 0;

  void _signalActivity() {
    final c = _activitySignal;
    _activitySignal = null;
    c?.complete();
  }

  /// 异步求值（前台等待语义）：结果为 promise 时泵微任务并等待
  /// in-flight 异步宿主调用直至 settle；rejected 抛 [JsEvalException]。
  /// 队空仍 pending（等的是未注册的异步源）返回 null。
  /// 经 [_serialized] 闸门串行（多前台泵交错的窗口收敛，见其注释）。
  Future<Object?> evaluateAsync(String script,
      {String? fileName, int flags = QjsEvalFlags.global}) {
    _checkDisposed();
    return _serialized(() => _runGuardedAsync(() async {
      final scriptPtr = script.toNativeUtf8();
      final namePtr = (fileName ?? 'script.js').toNativeUtf8();
      final out = _newSlot();
      try {
        final rc = _runGuarded(() => _bridge.eval(
            _ctxPointer, scriptPtr, _utf8Len(script), namePtr, flags, out));
        if (rc != 0) throw _takeException();
        final result = await _resolveResultAsync(out);
        _pumpUntilIdle();
        return result;
      } finally {
        _bridge.freeValue(_ctxPointer, out);
        _bridge.freeSlot(out);
        malloc
          ..free(scriptPtr)
          ..free(namePtr);
      }
    }));
  }

  /// 异步调用 JS 函数（[callFunction] 的 async 版，promise 语义同
  /// [evaluateAsync]）。drpy3 六环节调度入口。
  /// 经 [_serialized] 闸门串行（多前台泵交错的窗口收敛，见其注释）。
  Future<Object?> callAsync(Object? fn, List<Object?> args) {
    _checkDisposed();
    return _serialized(() => _runGuardedAsync(() async {
          switch (fn) {
            case JsFunctionRef ref:
              return _callSlotAsync(ref.slot, args);
            case String name:
              final target = getGlobalProperty(name);
              if (target is JsFunctionRef) {
                try {
                  return await _callSlotAsync(target.slot, args);
                } finally {
                  target.close();
                  _openFunctionRefs.remove(target);
                }
              }
              throw StateError('全局属性 $name 不是函数');
            default:
              throw StateError('callAsync 只接受 JsFunctionRef 或全局函数名');
          }
        }));
  }

  Future<Object?> _callSlotAsync(
      Pointer<QjsValue> funcSlot, List<Object?> args) async {
    final out = _callRaw(funcSlot, args);
    try {
      final result = await _resolveResultAsync(out);
      _pumpUntilIdle();
      return result;
    } finally {
      _bridge.freeValue(_ctxPointer, out);
      _bridge.freeSlot(out);
    }
  }

  Future<Object?> _resolveResultAsync(Pointer<QjsValue> slot) async {
    var state = _bridge.getPromiseState(_ctxPointer, slot);
    if (state < 0) return _jsToDart(slot, _Conv());
    while (state == 0) {
      _pumpForeground();
      state = _bridge.getPromiseState(_ctxPointer, slot);
      if (state != 0) break;
      if (_asyncInFlight.isNotEmpty) {
        _activityWaiters++;
        try {
          await _waitForActivity();
        } finally {
          _activityWaiters--;
        }
        state = _bridge.getPromiseState(_ctxPointer, slot);
        continue;
      }
      break;
    }
    if (state == 0) return null;
    final result = _newSlot();
    try {
      _bridge.getPromiseResult(_ctxPointer, slot, result);
      if (state == 2) throw _exceptionFromValue(result);
      return _jsToDart(result, _Conv());
    } finally {
      _bridge.freeValue(_ctxPointer, result);
      _bridge.freeSlot(result);
    }
  }

  /// 前台泵：job 异常抛给当前调用方（与 [_pumpUntilIdle] 的差异点）。
  void _pumpForeground() {
    _runGuarded(() {
      for (;;) {
        final refresh = _bridge.updateStackTop;
        if (refresh != null) refresh(_rt); // job 可能由迁移后的线程续跑（同上）
        final rc = _bridge.executePendingJob(_rt);
        if (rc == 0) return;
        if (rc < 0) throw _takeException();
      }
    });
  }

  Future<T> _runGuardedAsync<T>(Future<T> Function() body) async {
    // 栈基线刷新（isolate 线程迁移，2026-09-30）：所有执行链的汇聚点——
    // Dart isolate 会迁移 OS 线程，quickjs 栈检查基线（创建线程记录的
    // stack_top）与迁移后求值线程的栈地址差随机超过许可线 → 假 stack
    // overflow（512MB 许可仍炸，drpy3 worker isolate 真机实锤，md5 级
    // 浅调用即触发）。每入口以当前线程重算基线，彻底根治；顺带根治
    // dr2（qjs_worker）的偶发假爆栈。开销 = 一次取址，纳秒级。
    // 旧 so 无此导出时为 null（降级不刷新，功能可用）——上层可用
    // hasStackTopRefresh 探测并提示升级插件。
    final refresh = _bridge.updateStackTop;
    if (refresh != null) refresh(_rt);
    // deadline 不在这里设置（L2 修复，2026-10-26）：async body 会因
    // await _waitForActivity 挂起任意久，挂起期间保持截止期会打断其他
    // 调用方的同步 JS 段，并发调用方还会互相覆盖/提前清除。各同步
    // 执行点（eval/call/泵循环）经 _runGuarded 自带截止期。
    return await body();
  }

  /// so 是否支持栈基线刷新（qjs_update_stack_top，so 1.0.5+）。
  /// false = 加载的 so 过旧：功能可用但线程迁移宿主存在假 stack overflow
  /// 风险，宿主应提示升级 QJS 插件。
  bool get hasStackTopRefresh => _bridge.updateStackTop != null;

  /// 排空后台错误（后台泵吞掉的 job 异常 + timer 回调异常）。
  List<String> drainBackgroundErrors() {
    final out = List<String>.of(_backgroundErrors);
    _backgroundErrors.clear();
    return out;
  }

  /// 安装 setTimeout/clearTimeout/setInterval/clearInterval 宿主实现
  /// （Dart Timer 驱动）。回调经 [callAsync] 执行：回调内 await 异步宿主函数
  /// 可正常驱动；回调异常进后台错误（guarded timers 语义）。未触发的 Timer
  /// 计入 in-flight 活动集——evaluateAsync/callAsync 的前台泵会等它，而不是
  /// 队空提前放弃；setInterval 在 clearInterval 前持续计入活动。
  void installTimers() {
    registerFunction('__qjs_setTimeout', (args) {
      final fn = args.isNotEmpty ? args[0] : null;
      final ms = args.length > 1 ? (args[1] as num?)?.toInt() ?? 0 : 0;
      if (fn is! JsFunctionRef) return 0;
      final id = _nextTimerId++;
      _asyncInFlight.add(-id); // 负数与桥 pid 区分：未触发 Timer 是未来活动
      _timers[id] = Timer(Duration(milliseconds: ms), () {
        _timers.remove(id);
        unawaited(_fireTimer(fn, -id));
      });
      return id;
    });
    registerFunction('__qjs_clearTimeout', (args) {
      final id = args.isNotEmpty ? args[0] as num? : null;
      final t = _timers.remove(id?.toInt() ?? 0);
      if (t != null) {
        t.cancel();
        if (_asyncInFlight.remove(-(id!.toInt()))) _signalActivity();
      }
      return null;
    });
    registerFunction('__qjs_setInterval', (args) {
      final fn = args.isNotEmpty ? args[0] : null;
      final ms = args.length > 1 ? (args[1] as num?)?.toInt() ?? 0 : 0;
      if (fn is! JsFunctionRef) return 0;
      final id = _nextTimerId++;
      _asyncInFlight.add(-id);
      _intervals[id] =
          Timer.periodic(Duration(milliseconds: ms), (_) {
        unawaited(_fireInterval(fn, id));
      });
      return id;
    });
    registerFunction('__qjs_clearInterval', (args) {
      final id = args.isNotEmpty ? (args[0] as num?)?.toInt() : null;
      final t = id == null ? null : _intervals.remove(id);
      if (t != null) {
        t.cancel();
        if (_asyncInFlight.remove(-id!)) _signalActivity();
      }
      return null;
    });
    evaluate(
      'globalThis.setTimeout = (fn, ms) => __qjs_setTimeout(fn, ms ?? 0);'
      'globalThis.clearTimeout = (id) => __qjs_clearTimeout(id);'
      'globalThis.setInterval = (fn, ms) => __qjs_setInterval(fn, ms ?? 0);'
      'globalThis.clearInterval = (id) => __qjs_clearInterval(id);',
    );
  }

  /// timer 回调执行通道。
  ///
  /// 前台链正在 `_waitForActivity()` 挂起时不持有执行权（没有 JS 在跑），
  /// 此时若仍走 [callAsync] 抢 `_foregroundGate`，会与「等本回调 settle 的
  /// promise」互锁（setTimeout/setInterval 回调 resolve 前台 await 链的经典
  /// 死锁）。挂起期间直接执行；否则保持原有串行语义。
  Future<Object?> _callTimerFn(JsFunctionRef fn) {
    if (_activityWaiters == 0) return callAsync(fn, const []);
    return _runGuardedAsync(() => _callSlotAsync(fn.slot, const []));
  }

  /// setInterval 单次回调：异常进后台错误，不打断后续周期。
  Future<void> _fireInterval(JsFunctionRef fn, int id) async {
    try {
      await _callTimerFn(fn);
    } catch (e) {
      _backgroundErrors.add('interval: $e');
    }
  }

  Future<void> _fireTimer(JsFunctionRef fn, int key) async {
    try {
      await _callTimerFn(fn);
    } catch (e) {
      _backgroundErrors.add('timer: $e');
    } finally {
      _asyncInFlight.remove(key);
      _signalActivity();
    }
  }

  /// drpy3 bundle 装载前置垫片：bundle 的桥表（bundle **原样复用，零改包**，
  /// 其桥表名恰好叫 `globalThis.fjs`，与已弃用的 fjs 引擎无关）、timers。
  /// [bridge] 收到 bundle 发来的 `{action, ...}` 消息（req/loadAsset/getProxy/
  /// evalModule 协议与 DsPlayer Drpy3BridgeHandlers 完全一致）。须在装载
  /// bundle 之前调用。
  ///
  /// atob/btoa 由引擎原生注入（quickjs.c 的 JS_AddIntrinsicAToB 随
  /// JS_NewContext 无条件注册），不需要 JS 兜底。
  void installDrpy3Shim(Future<Object?> Function(Object? message) bridge) {
    registerAsyncFunction('__qjs_bridge_call', (args) => bridge(args.first));
    installTimers();
    evaluate('''
globalThis.fjs = { bridge_call: (msg) => globalThis.__qjs_bridge_call(msg) };
// setImmediate/clearImmediate：emscripten 胶水的 nextTick 探测/直接引用需要
// （央视频 _lib.cctv.worker.new.js 执行即报 "'setImmediate' is not defined"，
// 2026-09-28 实锤）。引擎只有 setTimeout 系，用 0ms 等价模拟。
// ⚠️ 勿用箭头函数 rest 参数（...args）——so 内置 quickjs 对该写法求值报
// "expecting ';'"（语法子集兼容坑，function 形态无此问题）
if (typeof globalThis.setImmediate === 'undefined') {
  globalThis.setImmediate = function (fn) { return setTimeout(fn, 0); };
  globalThis.clearImmediate = function (id) { clearTimeout(id); };
}
''');
  }

  /// 注册源码模块供动态 `import(name)` 加载（drpy3 胶水的 evalModule 经此
  /// drpy3 胶水的 evalModule 经此注册源）。名字一经 import 不可替换
  /// （quickjs 模块缓存语义）——源热更需要用新名字重建调用。
  void registerModule(String name, String source) {
    final existing = _moduleLoader;
    if (existing == null) {
      _moduleLoader = _InlineModuleLoader({name: source});
    } else if (existing is _InlineModuleLoader) {
      existing.modules[name] = source;
    } else {
      throw StateError('registerModule 与自定义 JsModuleLoader 冲突');
    }
  }

  /// 装载 ESM 模块源码（经内置模块表）并把 [exports] 导出挂为
  /// `__<导出名>` 全局函数——qjs_ultra 没有 rquickjs 的
  /// `engine.call(module, method)` 调度面，drpy3 六环节经此暴露
  /// （callAsync('__drpy3Call', ...)）。含顶层 await 的模块会等到装载完成。
  Future<void> loadModuleToGlobals(
    String moduleName,
    String source, {
    List<String> exports = const [
      'drpy3Setup',
      'drpy3Load',
      'drpy3Call',
      'drpy3Capabilities',
      'drpy3Sweep',
      'drpy3StoreExport',
      'drpy3StoreImport',
    ],
  }) {
    registerModule(moduleName, source);
    final attach = exports.map((e) => 'g.__$e = m.$e;').join('\n  ');
    return evaluateAsync('''
(async () => {
  const m = await import('$moduleName');
  const g = globalThis;
  $attach
})()
''');
  }

  @override
  void runGC() {
    _checkDisposed();
    _bridge.runGc(_rt);
  }

  @override
  JsMemoryUsage? getMemoryUsage() {
    _checkDisposed();
    final mallocSize = malloc<Int64>();
    final usedSize = malloc<Int64>();
    try {
      _bridge.memoryUsage(_rt, mallocSize, usedSize);
      return JsMemoryUsage(
        mallocSize: mallocSize.value,
        memoryUsedSize: usedSize.value,
      );
    } finally {
      malloc
        ..free(mallocSize)
        ..free(usedSize);
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final t in _timers.values) {
      t.cancel();
    }
    _timers.clear();
    for (final t in _intervals.values) {
      t.cancel();
    }
    _intervals.clear();
    for (final ref in List<JsFunctionRef>.of(_openFunctionRefs)) {
      ref.close();
    }
    _openFunctionRefs.clear();
    _hostFunctions.clear();
    _bridge
      ..clearCallbacks(_ctxPointer) // per-ctx 回调表释放（必须先于 free ctx）
      ..freeContext(_ctxPointer)
      ..freeRuntime(_rt);
    // NativeCallable.close() 必须在引擎线程执行（isolateLocal 约束）——
    // dispose 由 worker isolate 内的 destroy 消息驱动，天然满足
    _hostCallCb?.close();
    _moduleLoadCb?.close();
    _normalizeCb?.close();
    _hostCallCb = null;
    _moduleLoadCb = null;
    _normalizeCb = null;
  }

  // ---------- Dart → JS 回调（bridge.c 触发） ----------

  void _hostCallImpl(
    int id,
    Pointer<Void> ctx,
    int argc,
    Pointer<QjsValue> argv,
    Pointer<QjsValue> ret,
  ) {
    // native callback 内禁止任何 Dart 异常穿透：Dart 异常沿 FFI 栈
    // 传播时，quickjs 不感知并继续执行 JS，再次进入任一 native
    // callback 即 SIGABRT「Cannot invoke native callback while unwind
    // error propagates」（真机多源切换闪退实锤）——最外层兜底封死
    try {
      _hostCallInner(id, argc, argv, ret);
    } catch (e) {
      ret.ref
        ..u.u64 = 0
        ..tag = QjsTag.exception;
    }
  }

  void _hostCallInner(
    int id,
    int argc,
    Pointer<QjsValue> argv,
    Pointer<QjsValue> ret,
  ) {
    final fn = _hostFunctions[id];
    if (fn == null) return;
    final cx = _Conv();
    final args = <Object?>[
      for (var i = 0; i < argc; i++) _jsToDart(argv + i, cx),
    ];
    try {
      final result = fn(args);
      _dartToJs(result, ret);
    } catch (e) {
      // Dart 异常转 JS Error，让 JS 侧可以 try/catch（conformance 覆盖）
      final msgPtr = e.toString().toNativeUtf8();
      try {
        _bridge.throwNativeError(_ctxPointer, msgPtr);
      } finally {
        malloc.free(msgPtr);
      }
      ret.ref
        ..u.u64 = 0
        ..tag = QjsTag.exception;
    }
  }

  int _moduleLoadImpl(
    Pointer<Void> ctx,
    Pointer<Utf8> namePtr,
    Pointer<Pointer<Uint8>> outBuf,
    Pointer<Int32> outLen,
  ) {
    // 异常禁止穿透（同 _hostCallImpl 注释）：返回 0 让 quickjs 走
    // 「模块未找到」的常规 JS 异常路径
    try {
      return _moduleLoadInner(namePtr, outBuf, outLen);
    } catch (e) {
      return 0;
    }
  }

  int _moduleLoadInner(
    Pointer<Utf8> namePtr,
    Pointer<Pointer<Uint8>> outBuf,
    Pointer<Int32> outLen,
  ) {
    final loader = _moduleLoader;
    if (loader == null) return 0;
    final name = namePtr.toDartString();
    // 优先 bytecode；否则回退源码文本，交由 C 桥 loader 直接
    // JS_Eval(COMPILE_ONLY)（对齐 Java 版 ModuleLoader 行为，
    // 避免多余的 WriteObject/ReadObject 往返与 loader 内 ResolveModule）。
    final bytes = loader.getModuleBytecode(name);
    if (bytes != null) {
      // C 堆分配（qjs_alloc_buffer）：C 侧 loader trampoline 会 free——
      // Dart malloc 与 MinGW DLL 堆不同源，跨堆 free 在 Windows 上崩
      final buf = _bridge.allocBuffer(bytes.length).cast<Uint8>();
      buf.asTypedList(bytes.length).setAll(0, bytes);
      outBuf.value = buf;
      outLen.value = bytes.length;
      return 1; // bytecode
    }
    final source = loader.getModuleSource(name);
    if (source == null) return 0;
    final srcBytes = utf8.encode(source);
    final buf = _bridge.allocBuffer(srcBytes.length).cast<Uint8>();
    buf.asTypedList(srcBytes.length).setAll(0, srcBytes);
    outBuf.value = buf;
    outLen.value = srcBytes.length;
    return 2; // 源码文本（len 字节、无 NUL；终结符由 C 侧 trampoline 统一补齐）
  }

  int _normalizeImpl(
    Pointer<Utf8> basePtr,
    Pointer<Utf8> namePtr,
    Pointer<Pointer<Utf8>> out,
  ) {
    // 异常禁止穿透（同 _hostCallImpl 注释）
    try {
      return _normalizeInner(basePtr, namePtr, out);
    } catch (e) {
      return 0;
    }
  }

  int _normalizeInner(
    Pointer<Utf8> basePtr,
    Pointer<Utf8> namePtr,
    Pointer<Pointer<Utf8>> out,
  ) {
    final loader = _moduleLoader;
    if (loader == null) return 0;
    final normalized = loader.normalizeName(
      basePtr.toDartString(),
      namePtr.toDartString(),
    );
    final bytes = utf8.encode(normalized);
    // C 堆分配（qjs_alloc_buffer）：C 侧 trampoline 会 free（跨堆 free 会崩）
    final ptr = _bridge.allocBuffer(bytes.length + 1).cast<Uint8>();
    ptr.asTypedList(bytes.length).setAll(0, bytes);
    ptr[bytes.length] = 0;
    out.value = ptr.cast();
    return 1;
  }

  // ---------- 值编组 ----------

  Pointer<QjsValue> _newSlot() => malloc<QjsValue>();

  Object? _jsToDart(Pointer<QjsValue> slot, _Conv cx) {
    switch (_bridge.getTag(slot)) {
      case QjsTag.int_:
        // 与 C 侧 `JS_VALUE_GET_INT(v) = (int)(v).u.uint64` 对齐：u64 是无符号
        // 容器，负数是二补码，**必须做 int32 有符号转换**。直接返回 u64 会把
        // -42 读成 4294967254（2026-09-21 CI 真实引擎测试抓到）。
        return slot.ref.u.u64.toSigned(32);
      case QjsTag.bool_:
        return slot.ref.u.u64 != 0;
      case QjsTag.float64:
        return slot.ref.u.d;
      case QjsTag.string:
      case QjsTag.stringRope:
        // STRING_ROPE（长字符串拼接的 rope 结构）同样用 JS_ToCStringLen
        // 展开，与普通 string 走同一条读取路径。
        return _readCString(slot);
      case QjsTag.symbol:
      case QjsTag.bigInt:
        // core 契约：Symbol 转 String；BigInt 保任意精度（十进制文本），
        // 不得静默丢弃或降 double。JS_ToCStringLen 对 symbol 产出
        // description、bigInt 产出十进制文本。
        final s = _readCString(slot);
        return s ?? slot.ref.u.u64.toString();
      case QjsTag.null_:
      case QjsTag.undefined:
        return null;
      case QjsTag.object:
        return _objectToDart(slot, cx);
      default:
        return null;
    }
  }

  String? _readCString(Pointer<QjsValue> slot) {
    final outPtr = malloc<Pointer<Utf8>>();
    final lenPtr = malloc<Int32>();
    try {
      final rc = _bridge.toCString(_ctxPointer, slot, outPtr, lenPtr);
      if (rc != 0) return null;
      final s = outPtr.value.toDartString();
      _bridge.freeBuffer(outPtr.value.cast());
      return s;
    } finally {
      malloc
        ..free(outPtr)
        ..free(lenPtr);
    }
  }

  Object? _objectToDart(Pointer<QjsValue> slot, _Conv cx) {
    // 护栏（深度/节点上限）：超限/循环处降级 null——宁可丢值不可打爆宿主栈
    if (++cx.nodes > _Conv.maxNodes || ++cx.depth > _Conv.maxDepth) {
      return null;
    }
    // JSObject* 在一次转换遍历中稳定，可作循环身份（仅 64 位，见文件头约定）
    final identity = slot.ref.u.u64;
    if (!cx.active.add(identity)) return null;
    try {
      // TypedArray / ArrayBuffer？直接回读为 Uint8List。
      // 必须放在数组判定之前（TypedArray 也是 object tag）。
      final bytes = _tryReadBytes(slot);
      if (bytes != null) return bytes;

      // Date？借道 getTime()（不碰引擎内部表示）。
      // Invalid Date（NaN）不算命中，继续走对象路径。
      final ms = malloc<Double>();
      try {
        if (_bridge.getDateMs(_ctxPointer, slot, ms) == 0 &&
            !ms.value.isNaN) {
          return DateTime.fromMillisecondsSinceEpoch(ms.value.round());
        }
      } finally {
        malloc.free(ms);
      }

      // 数组？用引擎内置 JS_IsArray 精确判定（替代 length 属性猜测：
      // 旧方案对 {length: 3} 这类普通对象会误判成数组）。
      if (_bridge.isArray(_ctxPointer, slot) != 0) {
        final lenSlot = _newSlot();
        try {
          final namePtr = 'length'.toNativeUtf8();
          try {
            _bridge.getProp(_ctxPointer, slot, namePtr, lenSlot);
          } finally {
            malloc.free(namePtr);
          }
          final n = lenSlot.ref.u.u64;
          final list = <Object?>[];
          for (var i = 0; i < n; i++) {
            final item = _newSlot();
            try {
              _bridge.getPropU32(_ctxPointer, slot, i, item);
              list.add(_jsToDart(item, cx));
            } finally {
              _bridge.freeValue(_ctxPointer, item);
              _bridge.freeSlot(item);
            }
          }
          return list;
        } finally {
          _bridge.freeValue(_ctxPointer, lenSlot);
          _bridge.freeSlot(lenSlot);
        }
      }

      // 函数？
      if (_bridge.isFunction(_ctxPointer, slot) != 0) {
        final refSlot = _newSlot();
        _bridge.dupValue(_ctxPointer, slot);
        _bridge.valueMove(refSlot, slot);
        final ref = JsFunctionRef._(this, refSlot);
        _openFunctionRefs.add(ref);
        return ref;
      }

      // 普通对象 → Map。
      // 属性名枚举用 bridge 的 qjs_own_property_names（JS_GetOwnPropertyNames，
      // 仅枚举可枚举 string key），替代早期「临时挂全局 + evaluate」的 hack。
      final names = _ownPropertyNames(slot);
      if (names == null) return null;

      final map = <String, Object?>{};
      for (final name in names) {
        final value = _newSlot();
        try {
          final namePtr = name.toNativeUtf8();
          try {
            _bridge.getProp(_ctxPointer, slot, namePtr, value);
          } finally {
            malloc.free(namePtr);
          }
          map[name] = _jsToDart(value, cx);
        } finally {
          _bridge.freeValue(_ctxPointer, value);
          _bridge.freeSlot(value);
        }
      }
      return map;
    } finally {
      cx.active.remove(identity);
      cx.depth--;
    }
  }

  /// 尝试把 JS 值读成 Uint8List（Uint8Array / ArrayBuffer）。
  /// 非二进制值返回 null。成功时字节是 C 侧 malloc 的副本，
  /// 拷贝进 Dart 后 C 缓冲立即释放。
  Uint8List? _tryReadBytes(Pointer<QjsValue> slot) {
    final outPtr = malloc<Pointer<Uint8>>();
    final lenPtr = malloc<Int32>();
    try {
      final rc = _bridge.getBytes(_ctxPointer, slot, outPtr, lenPtr);
      if (rc != 0) return null;
      final len = lenPtr.value;
      final bytes = Uint8List(len);
      bytes.setAll(0, outPtr.value.asTypedList(len));
      _bridge.freeBuffer(outPtr.value.cast());
      return bytes;
    } finally {
      malloc
        ..free(outPtr)
        ..free(lenPtr);
    }
  }

  /// 枚举对象自身可枚举 string 属性名，失败（含异常挂起）返回 null。
  List<String>? _ownPropertyNames(Pointer<QjsValue> slot) {
    final namesPtr = malloc<Pointer<Pointer<Utf8>>>();
    final countPtr = malloc<Uint32>();
    try {
      final rc = _bridge.ownPropertyNames(_ctxPointer, slot, namesPtr, countPtr);
      if (rc != 0) return null;
      final count = countPtr.value;
      final list = <String>[];
      for (var i = 0; i < count; i++) {
        final p = namesPtr.value[i];
        if (p != nullptr) list.add(p.toDartString());
      }
      _bridge.freeBuffer(namesPtr.value.cast());
      return list;
    } finally {
      malloc
        ..free(namesPtr)
        ..free(countPtr);
    }
  }

  void _dartToJs(Object? value, Pointer<QjsValue> out) {
    switch (value) {
      case null:
        _bridge.makeUndefined(out);
      case bool b:
        _bridge.makeBool(_ctxPointer, out, b ? 1 : 0);
      case _PendingPromiseHandle h:
        // 异步桥返回通道：promise 引用移交 out，载体槽立即释放
        _bridge.valueMove(out, h.slot);
        _bridge.freeSlot(h.slot);
      case DateTime d:
        _bridge.newDate(_ctxPointer, d.millisecondsSinceEpoch.toDouble(), out);
      case int i:
        if (i >= -2147483648 && i <= 2147483647) {
          _bridge.makeInt32(_ctxPointer, out, i);
        } else if (i > 9007199254740991 || i < -9007199254740991) {
          // 超出 ±2^53（JSON 安全整数）：转 BigInt 保精度，降 double 丢位
          final text = i.toString();
          final ptr = text.toNativeUtf8();
          try {
            _bridge.newBigInt(_ctxPointer, ptr, _utf8Len(text), out);
          } finally {
            malloc.free(ptr);
          }
        } else {
          _bridge.makeFloat64(_ctxPointer, out, i.toDouble());
        }
      case double d:
        _bridge.makeFloat64(_ctxPointer, out, d);
      case String s:
        final ptr = s.toNativeUtf8();
        try {
          _bridge.newString(_ctxPointer, ptr, _utf8Len(s), out);
        } finally {
          malloc.free(ptr);
        }
      case _HostFunctionHandle handle:
        _bridge.newHostFunction(_ctxPointer, handle.id, out);
      case JsFunctionRef ref:
        _bridge.dupValue(_ctxPointer, ref.slot);
        _bridge.valueMove(out, ref.slot);
      case Map m:
        _bridge.newObject(_ctxPointer, out);
        m.forEach((k, v) {
          final child = _newSlot();
          try {
            _dartToJs(v, child);
            final keyPtr = k.toString().toNativeUtf8();
            try {
              _bridge.setProp(_ctxPointer, out, keyPtr, child);
            } finally {
              malloc.free(keyPtr);
            }
          } finally {
            _bridge.freeSlot(child);
          }
        });
      case Uint8List bytes:
        // core 契约：Uint8List 映射为 JS TypedArray（非 JS Array of int）。
        // 必须放在 List 之前（Uint8List 是 List<int> 的子类型）。
        if (bytes.isEmpty) {
          _bridge.newUint8Array(_ctxPointer, nullptr, 0, out);
        } else {
          final dataPtr = malloc<Uint8>(bytes.length);
          try {
            dataPtr.asTypedList(bytes.length).setAll(0, bytes);
            _bridge.newUint8Array(_ctxPointer, dataPtr, bytes.length, out);
          } finally {
            malloc.free(dataPtr);
          }
        }
      case List l:
        _bridge.newArray(_ctxPointer, out);
        for (var i = 0; i < l.length; i++) {
          final child = _newSlot();
          try {
            _dartToJs(l[i], child);
            _bridge.setPropU32(_ctxPointer, out, i, child);
          } finally {
            _bridge.freeSlot(child);
          }
        }
      default:
        _bridge.makeUndefined(out);
    }
  }

  /// 取走 pending 异常并拆解为结构化 [JsEvalException]（name/message/stack
  /// 一次取全，按 name 归类，syntax 错误从 stack 解析行号/列号）。
  JsEvalException _takeException() {
    final namePtr = malloc<Pointer<Utf8>>();
    final msgPtr = malloc<Pointer<Utf8>>();
    final stackPtr = malloc<Pointer<Utf8>>();
    try {
      _bridge.getExceptionDetails(_ctxPointer, namePtr, msgPtr, stackPtr);
      return _buildException(
        _optNativeText(namePtr.value),
        _optNativeText(msgPtr.value),
        _optNativeText(stackPtr.value),
      );
    } finally {
      malloc
        ..free(namePtr)
        ..free(msgPtr)
        ..free(stackPtr);
    }
  }

  /// 从 promise rejection reason 值构造结构化异常。
  JsEvalException _exceptionFromValue(Pointer<QjsValue> reason) {
    final text = _readCString(reason);
    return _buildException(
      _readPropText(reason, 'name'),
      _readPropText(reason, 'message'),
      _readPropText(reason, 'stack'),
      fallbackText: text,
    );
  }

  String? _readPropText(Pointer<QjsValue> obj, String prop) {
    final slot = _newSlot();
    try {
      final namePtr = prop.toNativeUtf8();
      try {
        _bridge.getProp(_ctxPointer, obj, namePtr, slot);
      } finally {
        malloc.free(namePtr);
      }
      if (_bridge.getTag(slot) == QjsTag.undefined) return null;
      return _readCString(slot);
    } finally {
      _bridge.freeValue(_ctxPointer, slot);
      _bridge.freeSlot(slot);
    }
  }

  String? _optNativeText(Pointer<Utf8> p) {
    if (p == nullptr) return null;
    final s = p.toDartString();
    _bridge.freeBuffer(p.cast());
    return s;
  }

  JsEvalException _buildException(
    String? name,
    String? message,
    String? stack, {
    String? fallbackText,
  }) {
    final kind = _classifyError(name, message, _deadlineActive);
    final pos =
        kind == JsErrorKind.syntax && stack != null ? _parseStackPosition(stack) : null;
    final text = (message != null && message.isNotEmpty)
        ? (name != null ? '$name: $message' : message)
        : (fallbackText != null && fallbackText.isNotEmpty
            ? fallbackText
            : 'JS exception');
    return JsEvalException(
      text,
      name: name,
      stack: stack,
      line: pos?.$1,
      column: pos?.$2,
      errorKind: kind,
    );
  }

  /// 按 Error.name 归类（最小分类表）。本内核栈溢出/中断/OOM
  /// 都走 InternalError（JS 侧无 InternalError 构造器，用户抛不出，
  /// 不需要防伪造消息匹配）；TypeError/ReferenceError 等用户可
  /// throw 伪造，但对诊断只影响分类字符串，不影响行为。
  static JsErrorKind _classifyError(
      String? name, String? message, bool inDeadline) {
    switch (name) {
      case 'SyntaxError':
        return JsErrorKind.syntax;
      case 'TypeError':
        return JsErrorKind.type;
      case 'ReferenceError':
        return JsErrorKind.reference;
      case 'RangeError':
        return JsErrorKind.range;
      case 'InternalError':
        if (message != null) {
          if (message.contains('stack overflow')) {
            return JsErrorKind.stackOverflow;
          }
          if (message.contains('out of memory')) {
            return JsErrorKind.memoryLimit;
          }
          if (message.contains('interrupted')) {
            return inDeadline ? JsErrorKind.timeout : JsErrorKind.interrupted;
          }
        }
        return JsErrorKind.generic;
      default:
        return JsErrorKind.generic;
    }
  }

  /// 从 stack 首帧解析位置，支持 `at fn (file:line:col)` 与 `at file:line:col`
  /// 两种形态。
  static (int, int)? _parseStackPosition(String stack) {
    for (final line in stack.split('\n')) {
      final m = RegExp(r'\(([^()]+):(\d+):(\d+)\)').firstMatch(line) ??
          RegExp(r'at\s+([^(\s]+):(\d+):(\d+)').firstMatch(line);
      if (m != null) {
        return (int.parse(m.group(2)!), int.parse(m.group(3)!));
      }
    }
    return null;
  }

  void _checkDisposed() {
    if (_disposed) throw StateError('QuickjsEngine 已 dispose');
  }
}

class _QuickjsFactory implements JsEngineFactory {
  _QuickjsFactory(this.libPath);
  final String? libPath;

  @override
  String get name => 'quickjs-ffi';

  @override
  JsEngine create(JsEngineConfig config) =>
      QuickjsEngine.createWith(config, libPath: libPath);
}

/// evaluate / compile / call 失败时抛出。
///
/// [message] 为 "Name: message"（或兜底 coerce 文本）；[name] / [stack] 来自
/// JS Error 对象；[line] / [column] 由 stack 首帧解析（syntax 错误）；
/// [errorKind] 为结构化分类。
class JsEvalException implements Exception {
  JsEvalException(
    this.message, {
    this.name,
    this.stack,
    this.line,
    this.column,
    this.errorKind = JsErrorKind.generic,
  });

  final String message;
  final String? name;
  final String? stack;
  final int? line;
  final int? column;
  final JsErrorKind errorKind;

  @override
  String toString() => 'JsEvalException: $message';
}

/// JS 异常的结构化分类。
enum JsErrorKind {
  /// 墙钟超时被打断（JsEngineConfig.timeoutMs）。
  timeout,

  /// 手动中断（非超时场景的 interrupted）。
  interrupted,

  /// 引擎栈溢出（InternalError: stack overflow）。
  stackOverflow,

  /// 内存水位触顶（InternalError: out of memory）。
  memoryLimit,

  /// 语法错误（可从 stack 取行号/列号）。
  syntax,

  /// TypeError。
  type,

  /// ReferenceError。
  reference,

  /// RangeError（用户主动抛出等）。
  range,

  /// 其余（用户 Error/字符串抛出等）。
  generic,
}

/// 值转换护栏状态：循环引用检测 +
/// 深度/节点上限。按次新建、逐层传参——宿主回调里可再嵌套 evaluate
/// （重入），不能放引擎字段。
class _Conv {
  static const maxDepth = 128;
  static const maxNodes = 100000;

  int depth = 0;
  int nodes = 0;
  final active = <int>{};
}

/// 异步桥的 pending promise 载体：宿主函数返回值通道中把 promise 引用
/// 移交给 JS（[_dartToJs] 消费后槽内存即释放）。
class _PendingPromiseHandle {
  _PendingPromiseHandle(this.slot);
  final Pointer<QjsValue> slot;
}

/// loadModuleToGlobals 的内置模块表（名字 → 源码）。bundle 已被 esbuild
/// 打平，动态 import 只命中精确模块名，无需相对解析。
class _InlineModuleLoader implements JsModuleLoader {
  _InlineModuleLoader(this.modules);
  final Map<String, String> modules;

  @override
  Uint8List? getModuleBytecode(String moduleName) => null;

  @override
  String? getModuleSource(String moduleName) => modules[moduleName];

  @override
  String normalizeName(String moduleBaseName, String moduleName) =>
      moduleName;
}
