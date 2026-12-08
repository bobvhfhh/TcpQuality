#define _GNU_SOURCE
#include <assert.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <sys/socket.h>
#include <unistd.h>

static int fixture_getsockopt(int, int, int, void *, socklen_t *);
static long fixture_syscall(long, ...);
#define getsockopt fixture_getsockopt
#define syscall fixture_syscall
#include "../tcpquality-tcpinfo.c"
#undef getsockopt
#undef syscall

static int short_reply;
static int socket_error;
static int output_error;
static int writes;
static char snapshot[256];

static int fixture_getsockopt(int fd, int level, int option, void *value,
                              socklen_t *length) {
  struct tcp_info kernel_info = {0};
  socklen_t returned;
  assert(fd == 42 && level == IPPROTO_TCP && option == TCP_INFO);
  if (socket_error) return -1;
  kernel_info.tcpi_total_retrans = 7;
  kernel_info.tcpi_data_segs_out = 30;
  kernel_info.tcpi_segs_out = 40;
  kernel_info.tcpi_bytes_retrans = 900;
  returned = short_reply
    ? offsetof(struct tcp_info, tcpi_total_retrans) + sizeof(kernel_info.tcpi_total_retrans)
    : sizeof(kernel_info);
  assert(*length >= returned);
  memcpy(value, &kernel_info, returned);
  *length = returned;
  return 0;
}

static long fixture_syscall(long number, ...) {
  va_list args;
  va_start(args, number);
  if (number == SYS_openat) {
    va_end(args);
    return output_error ? -1 : 99;
  }
  if (number == SYS_write) {
    int fd = va_arg(args, int);
    const char *line = va_arg(args, const char *);
    size_t length = va_arg(args, size_t);
    assert(fd == 99 && length < sizeof(snapshot));
    memcpy(snapshot, line, length);
    snapshot[length] = '\0';
    writes++;
    va_end(args);
    return (long)length;
  }
  assert(number == SYS_close);
  va_end(args);
  return 0;
}

static int fixture_connect_rejects_address(int fd, const struct sockaddr *address,
                                         socklen_t length) {
  (void)fd;
  (void)address;
  (void)length;
  errno = EFAULT;
  return -1;
}

int main(void) {
  tcpquality_output = "fixture-output";
  tcpquality_write_snapshot(42);
  assert(writes == 1 && strcmp(snapshot, "7|30|40|900\n") == 0);
  puts("PASS full TCP_INFO snapshot");

  short_reply = 1;
  tcpquality_write_snapshot(42);
  assert(writes == 2 && strcmp(snapshot, "7|0|0|0\n") == 0);
  puts("PASS short kernel TCP_INFO reply zeroes missing counters");

  socket_error = 1;
  tcpquality_write_snapshot(42);
  assert(writes == 2);
  puts("PASS getsockopt failure skips snapshot");

  socket_error = 0;
  output_error = 1;
  tcpquality_write_snapshot(42);
  assert(writes == 2);
  puts("PASS output failure skips snapshot");

  struct sockaddr_in address = {0};
  address.sin_family = AF_INET;
  address.sin_port = htons(443);
  assert(inet_pton(AF_INET, "8.8.8.8", &address.sin_addr) == 1);
  tcpquality_target_family = AF_INET;
  strcpy(tcpquality_target, "8.8.8.8");
  assert(tcpquality_is_target((const struct sockaddr *)&address, sizeof(address)));
  assert(!tcpquality_is_target((const struct sockaddr *)&address, sizeof(sa_family_t)));
  address.sin_port = htons(80);
  assert(!tcpquality_is_target((const struct sockaddr *)&address, sizeof(address)));
  assert(!tcpquality_is_target(NULL, 0));
  puts("PASS target port and sockaddr length checks");

  tcpquality_real_connect = fixture_connect_rejects_address;
  assert(connect(42, (const struct sockaddr *)1, sizeof(address)) == -1);
  assert(errno == EFAULT);
  puts("PASS rejected connect preserves EFAULT without reading invalid address");
  return 0;
}
