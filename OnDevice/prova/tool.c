// Temporaneo: chiama il compilatore di ToolchainKit da riga di comando (simctl spawn).
#include "ToolchainShim.h"
#include <stdio.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/time.h>
int main(int argc, const char **argv) {
  struct timeval a, b; gettimeofday(&a, 0);
  int rc = strcmp(argv[1], "link") ? otc_frontend(argc - 3, argv + 3, argv[2]) : otc_link(argc - 3, argv + 3, argv[2]);
  gettimeofday(&b, 0);
  struct rusage u; getrusage(RUSAGE_SELF, &u);
  printf("rc=%d reale=%.1f cpu=%.1f memoria=%ldMB", rc, (b.tv_sec - a.tv_sec) + (b.tv_usec - a.tv_usec) / 1e6,
         u.ru_utime.tv_sec + u.ru_stime.tv_sec + (u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6, u.ru_maxrss >> 20);
  return rc;
}
