/* 主机测试用的 libzmihomo.so 替身：同 zm_* C ABI（mihomo-mobile/zmihomo.go 头注释），行为最小化。
 * zm_url_test 在调用线程（napi async work 线程，相当于 Go 线程）上回调已安装的 socket 钩子，返回 {"rc":N}。 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef int (*zm_socket_hook_fn)(void *ctx, int fd, const char *network);
static zm_socket_hook_fn hook_fn;
static void *hook_ctx;
static int running;
static int64_t mem_limit;
static int64_t geo_ms = 15000;

static char *dup(const char *s) { char *p = malloc(strlen(s) + 1); strcpy(p, s); return p; }

char *zm_start(const char *home, const char *cfg, const char *ctl) {
  if (strstr(cfg, "bad")) return dup("parse config: bad");
  running = 1;
  return NULL;
}
char *zm_reload(const char *cfg) {
  if (!running) return dup("not running");
  return strstr(cfg, "bad") ? dup("parse config: bad") : NULL;
}
void zm_stop(void) { running = 0; }
int zm_running(void) { return running; }
void zm_traffic(int64_t *a, int64_t *b, int64_t *c, int64_t *d) {
  if (a) *a = 1; if (b) *b = 2; if (c) *c = 3000000000LL; if (d) *d = mem_limit;
}
int64_t zm_memory(void) { return geo_ms; }
void zm_set_memory_limit(int64_t b) { mem_limit = b; }
void zm_free_os_memory(void) {}
char *zm_url_test(const char *proxies, const char *url, int timeout_ms, int conc) {
  char buf[128];
  int rc = hook_fn ? hook_fn(hook_ctx, 42, url) : -1;
  snprintf(buf, sizeof buf, "{\"rc\":%d,\"timeout\":%d,\"conc\":%d}", rc, timeout_ms, conc);
  return dup(buf);
}
char *zm_logs(int64_t since, const char *lv, int limit) {
  char buf[128];
  snprintf(buf, sizeof buf, "{\"since\":%lld,\"level\":\"%s\",\"limit\":%d}", (long long)since, lv, limit);
  return dup(buf);
}
void zm_set_socket_hook(zm_socket_hook_fn fn, void *ctx) { hook_fn = fn; hook_ctx = ctx; }
void zm_set_geodata_timeout(int64_t ms) { geo_ms = ms; }
char *zm_version(void) { return dup("mihomo fake"); }
void zm_free(char *p) { free(p); }
