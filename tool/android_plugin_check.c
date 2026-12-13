// Run against the ARM64 library from this project's installed test APK.
// This standalone test never reads app data, device identifiers or the network.
#include <assert.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef NDEBUG
#error This test requires assertions.
#endif

typedef char *(*Make)(const char *);
typedef void (*Release)(void *);
typedef void *(*CreateEngine)(int, Make, Release);
typedef const char *(*Evaluate)(void *, const char *, int);
typedef int (*Failed)(void *);
typedef void (*Destroy)(void *);

static unsigned made, dropped, refused;
static void *live;

static char *make(const char *key) {
    if (strcmp(key, "bad") == 0) {
        ++refused;
        return NULL;
    }
    assert(!live && strcmp(key, "ping") == 0);
    live = strdup("pong");
    assert(live);
    ++made;
    return live;
}

static void drop(void *ptr) {
    assert(ptr && ptr == live);
    free(ptr);
    live = NULL;
    ++dropped;
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    void *library = dlopen(argv[1], RTLD_LOCAL | RTLD_NOW);
    if (!library) {
        fprintf(stderr, "Cannot load test library\n");
        return 3;
    }
    CreateEngine create = (CreateEngine)dlsym(library, "omni_create_v2");
    Evaluate eval = (Evaluate)dlsym(library, "omni_eval");
    Failed failed = (Failed)dlsym(library, "omni_failed");
    Destroy destroy = (Destroy)dlsym(library, "omni_destroy");
    assert(create && eval && destroy && failed);
    assert(!create(5000, NULL, drop));
    assert(!create(5000, make, NULL));
    const char *source =
        "(() => {"
        "  for (let i = 0; i < 128; i++) {"
        "    if (_digest('ping') !== 'pong') return 'mismatch';"
        "    try { _digest('bad'); return 'accepted'; }"
        "    catch (e) { if (!(e instanceof TypeError)) return 'type'; }"
        "    try { _digest('bad\\x00input'); return 'zero'; }"
        "    catch (e) { if (!(e instanceof RangeError)) return 'range'; }"
        "  }"
        "  return 'ok';"
        "})()";
    for (int i = 0; i < 8; i++) {
        void *engine = create(5000, make, drop);
        assert(engine);
        const char *out = eval(engine, source, 0);
        assert(!failed(engine) && out && strcmp(out, "ok") == 0);
        assert(made == dropped && !live);
        destroy(engine);
    }
    assert(made == 1024 && refused == 1024);
    printf("OK, 8 engines, %u allocated, %u released, %u rejected\n",
           made, dropped, refused);
    return dlclose(library);
}
