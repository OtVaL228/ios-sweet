/*
 * sweetstat NAME...: each sysctl string read once into a fixed buffer, e.g. the power census of xnu 0168-0169:
 *   sweetstat kern.sweetpower kern.sweettimers kern.sweetktop
 * The sysctl tool asks twice (size, then data), and these handlers give figures since their last call: its
 * second answer covers only the ~3 ms between the two. Read once to prime, then again after the interval wanted.
 * Build: xcrun -sdk iphoneos clang -arch arm64 -O2 -o sweetstat sweetstat.c; ldid -S on the phone.
 */
#include <stdio.h>
#include <sys/sysctl.h>

int main(int argc, char **argv)
{
	for (int i = 1; i < argc; i++) {
		char buf[4096];
		size_t len = sizeof(buf) - 1;
		if (sysctlbyname(argv[i], buf, &len, NULL, 0) != 0) {
			perror(argv[i]);
			continue;
		}
		buf[len] = 0;
		printf("%s: %s\n", argv[i], buf);
	}
	return 0;
}
