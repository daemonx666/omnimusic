import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:pointycastle/export.dart';

import '../db/store.dart';
import 'network.dart';

class PluginMemoryLimit implements Exception {
  const PluginMemoryLimit();
  @override
  String toString() => 'Plugin memory limit';
}

typedef _Digest = Pointer<Utf8> Function(Pointer<Utf8>);
const _asset = 'package:omnimusic/js';
@Native<
  Pointer<Void> Function(
    Int32,
    Pointer<NativeFunction<_Digest>>,
    Pointer<NativeFinalizerFunction>,
  )
>(assetId: _asset, symbol: 'omni_create_v2')
external Pointer<Void> _create(
  int timeout,
  Pointer<NativeFunction<_Digest>> digest,
  Pointer<NativeFinalizerFunction> releaseDigest,
);
@Native<Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Int32)>(
  assetId: _asset,
  symbol: 'omni_eval',
)
external Pointer<Utf8> _eval(
  Pointer<Void> js,
  Pointer<Utf8> source,
  int module,
);
@Native<Int32 Function(Pointer<Void>)>(assetId: _asset, symbol: 'omni_failed')
external int _failed(Pointer<Void> js);
@Native<Void Function(Pointer<Void>)>(assetId: _asset, symbol: 'omni_destroy')
external void _destroy(Pointer<Void> js);

Pointer<Utf8> _digest(Pointer<Utf8> data) {
  try {
    final a = jsonDecode(data.toDartString()) as List;
    if (a.length == 1) {
      return md5
          .convert(utf8.encode(a.first))
          .toString()
          .toNativeUtf8(allocator: malloc);
    }
    final cipher =
        PaddedBlockCipherImpl(PKCS7Padding(), ECBBlockCipher(AESEngine()))
          ..init(
            true,
            PaddedBlockCipherParameters<KeyParameter, Null>(
              KeyParameter(utf8.encode(a.first)),
              null,
            ),
          );
    return cipher
        .process(utf8.encode(a.last))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join()
        .toNativeUtf8(allocator: malloc);
  } catch (_) {
    return nullptr;
  }
}

const _host = r"""
const pending=new Map(), work=[], timers=new Set();
let seq=0, result=null;
const rpc=(method,...args)=>new Promise((resolve,reject)=>{
  const id=++seq; pending.set(id,{resolve,reject}); work.push({id,method,args});
});
function deliver(id,value,error){
  const p=pending.get(id);pending.delete(id);
  if(error)p.reject(Error(error));else p.resolve(value);
}
function poll(){return JSON.stringify(work.shift()||result);}
globalThis.console={log(){},info(){},warn(){},error(){},debug(){}};
globalThis.setTimeout=(fn,ms,...args)=>{
  const id=++seq;timers.add(id);rpc("sleep",ms).then(()=>{if(timers.delete(id))fn(...args)});return id;
};
globalThis.clearTimeout=id=>timers.delete(id);
globalThis.setInterval=(fn,ms,...args)=>{
  const id=++seq;timers.add(id);
  const run=()=>rpc("sleep",ms).then(()=>{if(timers.has(id)){fn(...args);run()}});
  run();return id;
};
globalThis.clearInterval=clearTimeout;
globalThis.URLSearchParams=class{
  constructor(query=""){this.a=typeof query==="string"?query.replace(/^\?/,"").split("&").filter(Boolean).map(s=>s.split("=").map(decodeURIComponent)):Object.entries(query)}
  append(k,v){this.a.push([k,v])} get(k){return this.a.find(a=>a[0]===k)?.[1]??null}
  delete(k){this.a=this.a.filter(a=>a[0]!==k)} set(k,v){this.delete(k);this.append(k,v)}
  toString(){return this.a.map(([k,v])=>encodeURIComponent(k)+"="+encodeURIComponent(v)).join("&")}
};
globalThis.URL=class{
  constructor(s,base){if(base&&!s.includes("://"))s=new URL(base).origin+"/"+s.replace(/^\//,"");
    const m=s.match(/^(https?:)\/\/([^/?#]+)([^?#]*)(\?[^#]*)?(#.*)?$/);
    if(!m)throw Error("URL");
    this.protocol=m[1];this.host=m[2];this.hostname=this.host.split(":")[0];this.origin=m[1]+"//"+m[2];this.pathname=m[3]||"/";this.searchParams=new URLSearchParams(m[4]);this.hash=m[5]||"";
  }
  get search(){return this.searchParams.toString()?"?"+this.searchParams:""}
  get href(){return this.origin+this.pathname+this.search+this.hash} toString(){return this.href}
};
globalThis.AbortController=class{
  constructor(){this.signal={aborted:false};this.listeners=[];this.signal.addEventListener=(name,fn)=>this.listeners.push(fn)}
  abort(){this.signal.aborted=true;for(const fn of this.listeners)fn()}
};
globalThis.fetch=async(url,opts={})=>{
  if(opts.signal?.aborted)throw Error("AbortError");
  if(opts.body instanceof URLSearchParams)opts.body=String(opts.body);
  const request=rpc("fetch",String(url),opts);
  const r=opts.signal?await Promise.race([request,new Promise((_,reject)=>opts.signal.addEventListener("abort",()=>reject(Error("AbortError"))))]):await request;
  r.headers.getSetCookie=()=>r.cookies;
  r.headers.get=k=>r.headers[k.toLowerCase()]??null;
  r.text=async()=>r.body;r.json=async()=>JSON.parse(r.body);return r;
};
const store=cfg.storage;
globalThis.host={platform:cfg.platform,arch:cfg.arch,dir:cfg.dir,dataDir:cfg.dataDir,
  setting:k=>cfg.settings[k],language:()=>cfg.language==="zh"?"zh-CN":cfg.language,t:k=>cfg.locales[k]||k,
  player:cfg.player,storage:{get:k=>store[k],set:(k,v)=>{store[k]=v},remove:k=>{delete store[k]}},
  crypto:{md5:s=>_digest(JSON.stringify([s])),aesEcbEncrypt:(k,s)=>_digest(JSON.stringify([k,s]))},
  openURL:u=>rpc("open",String(u)),waitForRedirect:o=>rpc("redirect",o),signInPrompt:o=>rpc("prompt",o)};
function start(){
  Promise.resolve().then(()=>_exports[cfg.fn](cfg.args)).then(value=>{
    result={done:true,value,storage:store};
  }).catch(e=>{result={done:true,error:String(e)}});
}
""";

Future<dynamic> _dispatch(
  Json job,
  Network net,
  SendPort? port,
  bool login,
) async {
  final args = job['args'] as List;
  switch (job['method']) {
    case 'sleep':
      await Future<void>.delayed(
        Duration(
          milliseconds: ((args.first as num?)?.toInt() ?? 0).clamp(1, 600000),
        ),
      );
      return null;
    case 'fetch':
      return net.fetch(args[0], object(args[1]));
    case 'open':
    case 'prompt':
      if (!login) throw StateError('Sign-in only');
      if (job['method'] == 'open' &&
          !allowed(Uri.parse(args.first), net.domains)) {
        throw StateError('Domain denied');
      }
      port?.send(job);
      return null;
    case 'redirect':
      if (!login || net.domains.isEmpty) throw StateError('Permission denied');
      final opt = object(args.first);
      final server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        opt['port'] as int,
      );
      try {
        final req = await server
            .firstWhere((r) {
              if (r.uri.path == opt['path']) return true;
              r.response.statusCode = 404;
              r.response.close();
              return false;
            })
            .timeout(
              Duration(
                milliseconds: (opt['timeout'] as int? ?? 600000).clamp(
                  100,
                  600000,
                ),
              ),
            );
        req.response.write('OmniMusic');
        await req.response.close();
        return req.uri.queryParameters;
      } finally {
        await server.close(force: true);
      }
    default:
      throw StateError('Unknown request');
  }
}

Future<Json> runPlugin(
  String source,
  Json config,
  List<String> domains, {
  int timeout = 30000,
  SendPort? port,
  ReceivePort? cancellation,
}) async {
  final js = _create(
    timeout,
    Pointer.fromFunction<_Digest>(_digest),
    malloc.nativeFree,
  );
  if (js == nullptr) throw StateError('QuickJS unavailable');
  final net = Network(domains);
  final cancelled = Completer<void>();
  final subscription = cancellation?.listen((_) {
    net.close();
    if (!cancelled.isCompleted) cancelled.complete();
  });
  final elapsed = Stopwatch()..start();
  String eval(String s, [int module = 0]) {
    if (s.contains('\x00')) throw const FormatException('NUL');
    final ptr = s.toNativeUtf8();
    try {
      final output = _eval(js, ptr, module).toDartString();
      final status = _failed(js);
      if (status == 2) throw TimeoutException('Plugin timeout');
      if (status == 3) throw const PluginMemoryLimit();
      if (status != 0) throw StateError(output);
      return output;
    } finally {
      malloc.free(ptr);
    }
  }

  try {
    eval('const cfg=JSON.parse(${jsonEncode(jsonEncode(config))});\n$_host');
    eval(source, 1);
    eval('start()');
    await Future<void>.delayed(Duration.zero);
    final cancelledResult = cancelled.future.then<Json>(
      (_) => {'revoked': true},
    );
    final pending = <int, Future<Json>>{};
    while (elapsed.elapsedMilliseconds < timeout) {
      if (cancelled.isCompleted) throw StateError('Plugin permission revoked');
      final message = jsonDecode(eval('poll()'));
      if (message != null) {
        final job = object(message);
        if (job['done'] == true) {
          if (job['error'] != null) throw StateError(job['error']);
          if (jsonEncode(job['storage']).length > 2097152) {
            throw StateError('Storage limit');
          }
          return job;
        }
        if (pending.length >= 32) throw StateError('Too many pending requests');
        final id = job['id'] as int;
        pending[id] = _dispatch(job, net, port, config['fn'] == 'signIn')
            .then<Json>(
              (value) => {'id': id, 'value': value},
              onError: (Object e) => {'id': id, 'error': e.toString()},
            );
        continue;
      }
      if (pending.isEmpty) throw StateError('Unresolved promise');
      final res = await Future.any<Json>([
        ...pending.values,
        cancelledResult,
      ]).timeout(Duration(milliseconds: timeout - elapsed.elapsedMilliseconds));
      if (res['revoked'] == true) throw StateError('Plugin permission revoked');
      pending.remove(res['id']);
      eval(
        'deliver(${res["id"]},${jsonEncode(res["value"])},${jsonEncode(res["error"])});',
      );
    }
    throw TimeoutException('Plugin timeout');
  } finally {
    await subscription?.cancel();
    cancellation?.close();
    net.close();
    _destroy(js);
  }
}
