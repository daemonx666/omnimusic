// QuickJS has no filesystem, process, native module loader or socket bindings.
#include "quickjs/quickjs.h"
#include <stdlib.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
#ifdef _WIN32
#include <windows.h>
#define API __declspec(dllexport)
static int64_t millis(void){return GetTickCount64();}
#else
#define API __attribute__((visibility("default")))
static int64_t millis(void){
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC,&ts);
  return (int64_t)ts.tv_sec*1000 + ts.tv_nsec/1000000;
}
#endif

typedef char *(*Crypto)(const char *);
typedef void (*ReleaseCrypto)(void *);
typedef struct {
  JSContext *ctx;
  JSRuntime *rt;
  int64_t until;
  const char *last;
  int failed;
  size_t used;
  int oom;
  Crypto crypto;
  ReleaseCrypto release_crypto;
} Engine;

// The allocator records a real allocation refusal independently of JS error text.
// Keep the payload aligned after advancing past the allocation header.
typedef union {
  size_t size;
#ifdef _WIN32
  // MSVC's C headers omit max_align_t. Preserve the Windows heap alignment.
  unsigned char padding[MEMORY_ALLOCATION_ALIGNMENT];
#else
  max_align_t align;
#endif
} Allocation;
#define OMNI_LIMIT ((size_t)128u << 20)
static void *omni_malloc(void *opaque, size_t size){
  Engine *e=opaque;
  if(size > SIZE_MAX-sizeof(Allocation) || e->used > OMNI_LIMIT ||
      size+sizeof(Allocation) > OMNI_LIMIT-e->used){e->oom=1;return NULL;}
  Allocation *a=malloc(sizeof(Allocation)+size);
  if(!a){e->oom=1;return NULL;}
  a->size=size; e->used+=size+sizeof(Allocation); return a+1;
}
static void *omni_calloc(void *opaque, size_t count, size_t size){
  Engine *e=opaque;
  if(size && count>SIZE_MAX/size){e->oom=1;return NULL;}
  size_t bytes=count*size;
  void *p=omni_malloc(opaque,bytes);
  if(p)memset(p,0,bytes);
  return p;
}
static void omni_free(void *opaque, void *ptr){
  if(!ptr)return;
  Engine *e=opaque; Allocation *a=(Allocation*)ptr-1;
  e->used-=a->size+sizeof(Allocation); free(a);
}
static void *omni_realloc(void *opaque, void *ptr, size_t size){
  if(!ptr)return omni_malloc(opaque,size);
  if(!size){omni_free(opaque,ptr);return NULL;}
  Engine *e=opaque; Allocation *a=(Allocation*)ptr-1;
  size_t old=a->size+sizeof(Allocation);
  if(size>SIZE_MAX-sizeof(Allocation) || e->used<old ||
      e->used-old>OMNI_LIMIT || size+sizeof(Allocation)>OMNI_LIMIT-(e->used-old)){e->oom=1;return NULL;}
  Allocation *b=realloc(a,sizeof(Allocation)+size);
  if(!b){e->oom=1;return NULL;}
  b->size=size; e->used=e->used-old+size+sizeof(Allocation); return b+1;
}
static size_t omni_usable_size(const void *ptr){
  return ptr ? ((const Allocation*)ptr-1)->size : 0;
}
static const JSMallocFunctions omni_allocators={
  omni_calloc,omni_malloc,omni_free,omni_realloc,omni_usable_size
};

static int interrupt(JSContext *ctx, void *opaque){
  return millis() >= ((Engine*)opaque)->until;
}
static JSValue digest(JSContext *ctx, JSValueConst self,int argc,JSValueConst *argv){
  if(argc!=1 || !JS_IsString(argv[0]))
    return JS_ThrowTypeError(ctx,"Expected crypto arguments");
  size_t length=0;
  const char *value=JS_ToCStringLen(ctx,&length,argv[0]);
  if(!value)return JS_EXCEPTION;
  // The temporary JSON, UTF-8 and cipher buffers in Dart are outside the
  // QuickJS heap. Bound them before forwarding data to the host isolate.
  if(length>(4u<<20) || memchr(value,0,length)!=NULL){
    JS_FreeCString(ctx,value);
    return JS_ThrowRangeError(ctx,"Invalid crypto input or input above 4 MiB");
  }
  Engine *e=JS_GetContextOpaque(ctx);
  char *out=e->crypto(value);
  JS_FreeCString(ctx,value);
  if(!out)return JS_ThrowTypeError(ctx,"Bad crypto arguments");
  JSValue result=JS_NewString(ctx,out);
  // Dart ffi.malloc can use a different heap from the C runtime on Windows.
  e->release_crypto(out);
  return result;
}
API Engine *omni_create_v2(int timeout, Crypto crypto, ReleaseCrypto release_crypto){
  if(!crypto || !release_crypto)return NULL;
  Engine *e=calloc(1,sizeof(Engine));
  if(!e)return NULL;
  e->rt=JS_NewRuntime2(&omni_allocators,e);
  if(!e->rt){free(e);return NULL;}
  JS_SetMaxStackSize(e->rt,512u<<10);
  e->ctx=JS_NewContext(e->rt);
  if(!e->ctx){JS_FreeRuntime(e->rt);free(e);return NULL;}
  e->until=millis()+timeout;
  e->crypto=crypto;
  e->release_crypto=release_crypto;
  JS_SetContextOpaque(e->ctx,e);
  JS_SetInterruptHandler(e->rt,interrupt,e);
  JSValue global=JS_GetGlobalObject(e->ctx);
  JS_SetPropertyStr(e->ctx,global,"_digest",JS_NewCFunction(e->ctx,digest,"_digest",1));
  JS_FreeValue(e->ctx,global);
  return e;
}
API const char *omni_eval(Engine *e,const char *source,int module){
  JSContext *c=e->ctx;
  e->oom=0;
  JS_UpdateStackTop(e->rt);
  if(e->last){JS_FreeCString(c,e->last);e->last=NULL;}
  JSValue result=JS_Eval(c,source,strlen(source),module?"plugin.js":"host.js",
      module ? JS_EVAL_TYPE_MODULE|JS_EVAL_FLAG_COMPILE_ONLY : JS_EVAL_TYPE_GLOBAL);
  if(module && !JS_IsException(result)){
    JSModuleDef *def=JS_VALUE_GET_PTR(result);
    result=JS_EvalFunction(c,result);
    if(!JS_IsException(result)){
      JSValue global=JS_GetGlobalObject(c);
      JS_SetPropertyStr(c,global,"_exports",JS_GetModuleNamespace(c,def));
      JS_FreeValue(c,global);
    }
  }
  JSContext *job=NULL;
  int status=0;
  while(!JS_IsException(result) && millis()<e->until && (status=JS_ExecutePendingJob(e->rt,&job))>0){}
  e->failed=0;
  if(JS_IsException(result)||status<0){
    JS_FreeValue(c,result);
    result=JS_GetException(c);
    e->failed=1;
  }
  if(module&&!e->failed)e->last=JS_ToCString(c,JS_UNDEFINED);
  else e->last=JS_ToCString(c,result);
  JS_FreeValue(c,result);
  if(millis()>=e->until){e->failed=2;return "Plugin timeout";}
  if(e->oom){e->failed=3;return "Plugin out of memory";}
  if(!e->last){e->failed=1;return "Plugin error";}
  return e->last;
}
API int omni_failed(Engine *e){return e->failed;}
API void omni_destroy(Engine *e){
  JS_UpdateStackTop(e->rt);
  if(e->last)JS_FreeCString(e->ctx,e->last);
  JS_FreeContext(e->ctx);
  JS_FreeRuntime(e->rt);
  free(e);
}
