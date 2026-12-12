/*
 * sweet-lpm: mirrors iOS's Low Power Mode into the kernel (xnu 0183, sysctl kern.sweet_lowpower): while it is
 * on the CPU governor drops the touch boost and aims at ~90 % busy, and SweetFramebuffer paces the UI to ~30 fps.
 * powerd publishes the mode as the state of notify com.apple.system.lowpowermode (and posts it on every change).
 * Idea from Project Relish's sweet-displayd (MIT); written for iOS 16 here.
 *
 *   sweet-lpm          follow the setting (launchd job com.sweet.lpm, KeepAlive)
 *   sweet-lpm -q       print the current state and exit
 */
#include <dispatch/dispatch.h>
#include <notify.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/sysctl.h>

#define LPM_NOTIFY "com.apple.system.lowpowermode"

static int check_token = NOTIFY_TOKEN_INVALID;
static int last = -1;

static int lpm_state(void)
{
	uint64_t state = 0;
	if (check_token == NOTIFY_TOKEN_INVALID &&
	    notify_register_check(LPM_NOTIFY, &check_token) != NOTIFY_STATUS_OK)
		return -1;
	if (notify_get_state(check_token, &state) != NOTIFY_STATUS_OK)
		return -1;
	return state != 0;
}

static void apply(const char *why)
{
	int on = lpm_state();
	if (on < 0 || on == last)
		return;
	if (sysctlbyname("kern.sweet_lowpower", NULL, NULL, &on, sizeof(on)) != 0) {
		perror("sweet-lpm: kern.sweet_lowpower (xnu 0183?)");
		return;
	}
	last = on;
	printf("sweet-lpm: Low Power Mode %s (%s)\n", on ? "on" : "off", why);
	fflush(stdout);
}

int main(int argc, char **argv)
{
	if (argc > 1 && !strcmp(argv[1], "-q")) {
		int on = lpm_state(), k = -1;
		size_t len = sizeof(k);
		(void)sysctlbyname("kern.sweet_lowpower", &k, &len, NULL, 0);
		printf("iOS Low Power Mode %d, kern.sweet_lowpower %d\n", on, k);
		return on < 0;
	}
	int token;
	if (notify_register_dispatch(LPM_NOTIFY, &token, dispatch_get_main_queue(), ^(int t) {
		(void)t;
		apply("changed");
	}) != NOTIFY_STATUS_OK) {
		fprintf(stderr, "sweet-lpm: notify_register_dispatch failed\n");
		return 1;
	}
	apply("start");
	dispatch_main();
}
