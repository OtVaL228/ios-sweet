/*
 * kmsg: print the kernel's message buffer (what dmesg shows), for reading the
 * SWEET lines over SSH on the live phone without touching the log partition
 * (dd from /dev/rufsroot0 on a running iOS takes the kernel down).
 * Root only: the kernel's proc_info PROC_INFO_CALL_KERNMSGBUF wants uid 0.
 * Usage: kmsg [PATTERN]  (only lines containing PATTERN)
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

int proc_kmsgbuf(void *buffer, unsigned int buffersize);

int
main(int argc, char **argv)
{
	int size = 0;
	size_t len = sizeof(size);
	if (sysctlbyname("kern.msgbuf", &size, &len, NULL, 0) != 0 || size <= 0) {
		size = 1 << 20;
	}
	char *buf = calloc(1, (size_t)size + 1);
	if (buf == NULL) {
		return 1;
	}
	int n = proc_kmsgbuf(buf, (unsigned int)size);
	if (n <= 0) {
		perror("proc_kmsgbuf (root?)");
		return 1;
	}
	buf[n < size ? n : size] = 0;
	if (argc < 2) {
		fwrite(buf, 1, strlen(buf), stdout);
		return 0;
	}
	for (char *line = strtok(buf, "\n"); line != NULL; line = strtok(NULL, "\n")) {
		if (strstr(line, argv[1]) != NULL) {
			puts(line);
		}
	}
	return 0;
}
