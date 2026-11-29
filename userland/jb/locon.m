/*
 * locon: Location Services on or off, as Settings does it (+[CLLocationManager setLocationServicesEnabled:]):
 * this port's Settings shows no Location Services row, and locationd starts with it off.
 *   locon [1|0]     no argument: print the state.
 *   locon auth BUNDLE-ID [STATUS]   an app's authorization, as Settings > Location Services sets it
 *                   (+setAuthorizationStatusByType:forBundleIdentifier:; STATUS 4 = while using, the default,
 *                   3 = always, 2 = never); with no row in Settings and no prompt answered, apps had none. Needs the locationd entitlements Settings has (locon-ents.plist: authorizeapplications, defaults_access, ...).
 * MIT, as userland/.
 */
#import <Foundation/Foundation.h>
#import <CoreLocation/CoreLocation.h>
#include <objc/message.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv)
{
	@autoreleasepool {
		Class c = [CLLocationManager class];
		SEL get = sel_registerName("locationServicesEnabled");
		SEL set = sel_registerName("setLocationServicesEnabled:");
		if (argc > 2 && !strcmp(argv[1], "auth")) {
			SEL as = sel_registerName("setAuthorizationStatusByType:forBundleIdentifier:");
			SEL ag = sel_registerName("authorizationStatusForBundleIdentifier:");
			if (![c respondsToSelector:as]) {
				printf("locon: no +setAuthorizationStatusByType:forBundleIdentifier:\n");
				return 1;
			}
			NSString *bid = [NSString stringWithUTF8String:argv[2]];
			int st = argc > 3 ? atoi(argv[3]) : 4;
			((void (*)(id, SEL, int, id))objc_msgSend)(c, as, st, bid);
			[[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1]];
			if ([c respondsToSelector:ag]) {
				int now = ((int (*)(id, SEL, id))objc_msgSend)(c, ag, bid);
				printf("%s: authorization %d (asked %d)\n", argv[2], now, st);
			}
			return 0;
		}
		if (argc > 1) {
			if (![c respondsToSelector:set]) {
				printf("locon: no +setLocationServicesEnabled:\n");
				return 1;
			}
			((void (*)(id, SEL, BOOL))objc_msgSend)(c, set, atoi(argv[1]) != 0);
			[[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1]];
		}
		BOOL on = ((BOOL (*)(id, SEL))objc_msgSend)(c, get);
		printf("Location Services: %s\n", on ? "on" : "off");
	}
	return 0;
}
