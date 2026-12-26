//
//  PFMoveApplication.m, version 1.25
//  LetsMove
//
//  Created by Andy Kim at Potion Factory LLC on 9/17/09
//
//  The contents of this file are dedicated to the public domain.
//
//  From https://github.com/Timing-GmbH/LetsMove, commit 9208052f0c8514dc450f055768f805ce3494d736.
//  Changed for Buoy: it no longer asks for an administrator password. Without permission to change the Applications
//  folder, it says to use Finder instead. A copy that fails part way is removed.
//  The question takes the keyboard focus.

#import "PFMoveApplication.h"

#import <AppKit/AppKit.h>
#import <dlfcn.h>
#import <sys/mount.h>
#import <sys/xattr.h>

@interface LetsMove : NSObject
@end

@implementation LetsMove
+ (NSBundle *)bundle {
	return [NSBundle bundleForClass:self];
}
@end

// Strings
// These are macros to be able to use custom i18n tools
#define _I10NS(nsstr) NSLocalizedStringFromTableInBundle(nsstr, @"MoveApplication", [LetsMove bundle], nil)
#define kStrMoveApplicationCouldNotMove _I10NS(@"Could not move to Applications folder")
#define kStrMoveApplicationQuestionTitle  _I10NS(@"Move to Applications folder?")
#define kStrMoveApplicationQuestionTitleHome _I10NS(@"Move to Applications folder in your Home folder?")
#define kStrMoveApplicationQuestionMessage _I10NS(@"I can move myself to the Applications folder if you'd like.")
#define kStrMoveApplicationButtonMove _I10NS(@"Move to Applications Folder")
#define kStrMoveApplicationButtonDoNotMove _I10NS(@"Do Not Move")
#define kStrMoveApplicationNoPermission _I10NS(@"I don't have permission to move myself there.")
#define kStrMoveApplicationUseFinder _I10NS(@"You can quit me and drag me there in Finder instead.")
#define kStrMoveApplicationQuestionInfoInDownloadsFolder _I10NS(@"This will keep your Downloads folder uncluttered.")
#define kStrMoveApplicationQuestionInfoDoesNotSupportDMGTiming _I10NS(@"Timing may not function properly when run from a disk image.\nIn particular, tracking cannot resume automatically after you reboot.")
#define kStrMoveApplicationQuestionInfoDoesNotSupportDMGNotTiming _I10NS(@"This app may not function properly when run from a disk image.\nIn particular, it cannot launch automatically after you reboot.")

// Needs to be defined for compiling under 10.5 SDK
#ifndef NSAppKitVersionNumber10_5
	#define NSAppKitVersionNumber10_5 949
#endif

// By default, we use a small control/font for the suppression button.
// If you prefer to use the system default (to match your other alerts),
// set this to 0.
#define PFUseSmallAlertSuppressCheckbox 1


static NSString *AlertSuppressKey = @"moveToApplicationsFolderAlertSuppress";
static BOOL MoveInProgress = NO;

// Helper functions
static NSString *OriginalBundlePath(void);
static BOOL IsTranslocatedPath(NSString *path);
static NSString *PreferredInstallLocation(BOOL *isUserDirectory);
static BOOL IsInApplicationsFolder(NSString *path);
static BOOL IsInDownloadsFolder(NSString *path);
static BOOL IsApplicationAtPathRunning(NSString *path);
static BOOL IsApplicationAtPathNested(NSString *path);
static NSString *ContainingDiskImageDevice(NSString *path);
static BOOL Trash(NSString *path);
static BOOL DeleteOrTrash(NSString *path);
static BOOL Install(NSString *srcPath, NSString *dstPath);
static BOOL CopyBundle(NSString *srcPath, NSString *dstPath);
static NSString *TemporaryPathNextTo(NSString *dstPath);
static BOOL IsCompleteCopy(NSString *srcPath, NSString *copyPath);
static void StripQuarantine(NSString *path);
static NSString *ShellQuotedString(NSString *string);
static void Relaunch(NSString *destinationPath);

// Main worker function
void PFMoveToApplicationsFolderIfNecessary(void) {

	// Make sure to do our work on the main thread.
	// Apparently Electron apps need this for things to work properly.
	if (![NSThread isMainThread]) {
		dispatch_async(dispatch_get_main_queue(), ^{
			PFMoveToApplicationsFolderIfNecessary();
		});
		return;
	}
	
	// Skip if user suppressed the alert before
	if ([[NSUserDefaults standardUserDefaults] boolForKey:AlertSuppressKey]) return;

	// Path of the bundle. Under App Translocation, this is where the app really is, not the read-only mount it runs from.
	NSString *bundlePath = OriginalBundlePath();

	// Check if the bundle is embedded in another application
	BOOL isNestedApplication = IsApplicationAtPathNested(bundlePath);

	// Skip if the application is already in some Applications folder,
	// unless it's inside another app's bundle.
	if (IsInApplicationsFolder(bundlePath) && !isNestedApplication) return;

	// OK, looks like we'll need to do a move - set the status variable appropriately
	MoveInProgress = YES;
	
	// File Manager
	NSFileManager *fm = [NSFileManager defaultManager];

	// Are we on a disk image?
	NSString *diskImageDevice = ContainingDiskImageDevice(bundlePath);

	// Since we are good to go, get the preferred installation directory.
	BOOL installToUserApplications = NO;
	NSString *applicationsDirectory = PreferredInstallLocation(&installToUserApplications);
	
	// Always install to /Applications.
	installToUserApplications = NO;
	applicationsDirectory = [[NSSearchPathForDirectoriesInDomains(NSApplicationDirectory, NSLocalDomainMask, YES) lastObject] stringByResolvingSymlinksInPath];
	
	NSString *bundleName = [bundlePath lastPathComponent];
	NSString *destinationPath = [applicationsDirectory stringByAppendingPathComponent:bundleName];

	// Check if we can write to the Applications directory
	BOOL noPermission = ([fm isWritableFileAtPath:applicationsDirectory] == NO);

	// Check if the destination bundle is already there but not writable
	noPermission |= ([fm fileExistsAtPath:destinationPath] && ![fm isWritableFileAtPath:destinationPath]);

	// Setup the alert
	__autoreleasing NSAlert *alert = [[NSAlert alloc] init];
	{
		NSString *informativeText = nil;

		NSString *messageText = (installToUserApplications ? kStrMoveApplicationQuestionTitleHome : kStrMoveApplicationQuestionTitle);
		if (diskImageDevice != nil) {
			messageText = [messageText stringByAppendingString:@"\n"];
			
			if ([NSBundle.mainBundle.bundleIdentifier containsString:@"Timing"]) {
				messageText = [messageText stringByAppendingString:kStrMoveApplicationQuestionInfoDoesNotSupportDMGTiming];
			} else {
				messageText = [messageText stringByAppendingString:kStrMoveApplicationQuestionInfoDoesNotSupportDMGNotTiming];
			}
		}
		[alert setMessageText:messageText];

		informativeText = kStrMoveApplicationQuestionMessage;

		if (noPermission) {
			informativeText = [@[kStrMoveApplicationNoPermission, kStrMoveApplicationUseFinder] componentsJoinedByString:@" "];
		}
		else if (IsInDownloadsFolder(bundlePath)) {
			informativeText = [informativeText stringByAppendingString:@" "];
			informativeText = [informativeText stringByAppendingString:kStrMoveApplicationQuestionInfoInDownloadsFolder];
		}

		[alert setInformativeText:informativeText];

		// Without permission there is nothing to choose, so the alert only gets its default OK button
		if (!noPermission) {
			// Add accept button
			[alert addButtonWithTitle:kStrMoveApplicationButtonMove];

			// Add deny button
			NSButton *cancelButton = [alert addButtonWithTitle:kStrMoveApplicationButtonDoNotMove];
			[cancelButton setKeyEquivalent:[NSString stringWithFormat:@"%C", 0x1b]]; // Escape key
		}

		// Setup suppression button
		[alert setShowsSuppressionButton:YES];

		if (PFUseSmallAlertSuppressCheckbox) {
			NSCell *cell = [[alert suppressionButton] cell];
			[cell setControlSize:NSControlSizeSmall];
			[cell setFont:[NSFont systemFontOfSize:[NSFont smallSystemFontSize]]];
		}
	}

	// Activate app -- work-around for focus issues related to "scary file from internet" OS dialog.
	// Done from the alert's run loop, because macOS ignores it before that (seen on 27.3), and keys would go to another app.
	[[NSRunLoop mainRunLoop] performInModes:@[NSModalPanelRunLoopMode] block:^{
		if (![NSApp isActive]) {
			[NSApp activateIgnoringOtherApps:YES];
		}
	}];

	if ([alert runModal] == NSAlertFirstButtonReturn && !noPermission) {
		NSLog(@"INFO -- Moving myself to the Applications folder");

		// Move
		// If a copy already exists in the Applications folder, Install() puts it in the Trash
		if ([fm fileExistsAtPath:destinationPath]) {
			// But first, make sure that it's not running
			if (IsApplicationAtPathRunning(destinationPath)) {
				// Give the running app focus and terminate myself
				NSLog(@"INFO -- Switching to an already running version");
				[[NSTask launchedTaskWithLaunchPath:@"/usr/bin/open" arguments:[NSArray arrayWithObject:destinationPath]] waitUntilExit];
				MoveInProgress = NO;
				exit(0);
			}
		}

		if (!Install(bundlePath, destinationPath)) {
			NSLog(@"ERROR -- Could not copy myself to %@", destinationPath);
			goto fail;
		}

		// Trash the original app. It's okay if this fails.
		// NOTE: This final delete does not work if the source bundle is in a network mounted volume.
		//       Calling rm or file manager's delete method doesn't work either. It's unlikely to happen
		//       but it'd be great if someone could fix this.
		// A path that is still translocated (its original could not be resolved) is left alone: Finder resolves it to
		// the original location, which can be the destination we just installed to.
		if (!isNestedApplication && diskImageDevice == nil && !IsTranslocatedPath(bundlePath) && !DeleteOrTrash(bundlePath)) {
			NSLog(@"WARNING -- Could not delete application after moving it to Applications folder");
		}

		// Relaunch.
		Relaunch(destinationPath);

		// Launched from within a disk image? -- unmount (if no files are open after 5 seconds,
		// otherwise leave it mounted).
		if (diskImageDevice && !isNestedApplication) {
			NSString *script = [NSString stringWithFormat:@"(/bin/sleep 5 && /usr/bin/hdiutil detach %@) &", ShellQuotedString(diskImageDevice)];
			[NSTask launchedTaskWithLaunchPath:@"/bin/sh" arguments:[NSArray arrayWithObjects:@"-c", script, nil]];
		}

		MoveInProgress = NO;
		exit(0);
	}
	// Save the alert suppress preference if checked
	else if ([[alert suppressionButton] state] == NSControlStateValueOn) {
		[[NSUserDefaults standardUserDefaults] setBool:YES forKey:AlertSuppressKey];
	}

	MoveInProgress = NO;
	return;

fail:
	{
		// Show failure message
		alert = [[NSAlert alloc] init];
		[alert setMessageText:kStrMoveApplicationCouldNotMove];
		[alert setInformativeText:kStrMoveApplicationUseFinder];
		[alert runModal];
		MoveInProgress = NO;
	}
}

BOOL PFMoveIsInProgress(void) {
    return MoveInProgress;
}

#pragma mark -
#pragma mark Helper Functions

static NSString *OriginalBundlePath(void) {
	NSURL *bundleURL = [[NSBundle mainBundle] bundleURL];

	// App Translocation (macOS 10.12+) runs a quarantined app that Finder did not move from a randomized read-only
	// mount. Every decision below must use the original location instead: whether the app is already in
	// /Applications, whether it is on a disk image, what to copy and what to delete. The functions that map the mount
	// back are not in the public SDK, so look them up at runtime (as in upstream's pull request #60) and fall back to
	// the bundle path if they are gone.
	Boolean (*mySecTranslocateIsTranslocatedURL)(CFURLRef path, bool *isTranslocated, CFErrorRef *error) =
		(Boolean (*)(CFURLRef, bool *, CFErrorRef *)) dlsym(RTLD_DEFAULT, "SecTranslocateIsTranslocatedURL");
	CFURLRef (*mySecTranslocateCreateOriginalPathForURL)(CFURLRef translocatedPath, CFErrorRef *error) =
		(CFURLRef (*)(CFURLRef, CFErrorRef *)) dlsym(RTLD_DEFAULT, "SecTranslocateCreateOriginalPathForURL");
	if (mySecTranslocateIsTranslocatedURL == NULL || mySecTranslocateCreateOriginalPathForURL == NULL) {
		NSLog(@"WARNING -- Could not look up the App Translocation functions");
		return [bundleURL path];
	}

	bool isTranslocated = false;
	if (!mySecTranslocateIsTranslocatedURL((__bridge CFURLRef)bundleURL, &isTranslocated, NULL) || !isTranslocated) {
		return [bundleURL path];
	}

	CFURLRef originalURL = mySecTranslocateCreateOriginalPathForURL((__bridge CFURLRef)bundleURL, NULL);
	if (originalURL == NULL) {
		NSLog(@"WARNING -- Could not resolve the original location of translocated '%@'", [bundleURL path]);
		return [bundleURL path];
	}

	NSString *originalPath = [(NSURL *)CFBridgingRelease(originalURL) path];
	NSLog(@"INFO -- Running translocated from '%@'", originalPath);
	return originalPath;
}

static BOOL IsTranslocatedPath(NSString *path) {
	return [path rangeOfString:@"/AppTranslocation/"].location != NSNotFound;
}

static NSString *PreferredInstallLocation(BOOL *isUserDirectory) {
	// Return the preferred install location.
	// Assume that if the user has a ~/Applications folder, they'd prefer their
	// applications to go there.

	NSFileManager *fm = [NSFileManager defaultManager];

	NSArray *userApplicationsDirs = NSSearchPathForDirectoriesInDomains(NSApplicationDirectory, NSUserDomainMask, YES);

	if ([userApplicationsDirs count] > 0) {
		NSString *userApplicationsDir = [userApplicationsDirs objectAtIndex:0];
		BOOL isDirectory;

		if ([fm fileExistsAtPath:userApplicationsDir isDirectory:&isDirectory] && isDirectory) {
			// User Applications directory exists. Get the directory contents.
			NSArray *contents = [fm contentsOfDirectoryAtPath:userApplicationsDir error:NULL];

			// Check if there is at least one ".app" inside the directory.
			for (NSString *contentsPath in contents) {
				if ([[contentsPath pathExtension] isEqualToString:@"app"]) {
					if (isUserDirectory) *isUserDirectory = YES;
					return [userApplicationsDir stringByResolvingSymlinksInPath];
				}
			}
		}
	}

	// No user Applications directory in use. Return the machine local Applications directory
	if (isUserDirectory) *isUserDirectory = NO;

	return [[NSSearchPathForDirectoriesInDomains(NSApplicationDirectory, NSLocalDomainMask, YES) lastObject] stringByResolvingSymlinksInPath];
}

static BOOL IsInApplicationsFolder(NSString *path) {
	// Check all the normal Application directories
	NSArray *applicationDirs = NSSearchPathForDirectoriesInDomains(NSApplicationDirectory, NSAllDomainsMask, YES);
	for (NSString *appDir in applicationDirs) {
		if ([path hasPrefix:appDir]) return YES;
	}

	// Also, handle the case that the user has some other Application directory (perhaps on a separate data partition).
	if ([[path pathComponents] containsObject:@"Applications"]) return YES;

	return NO;
}

static BOOL IsInDownloadsFolder(NSString *path) {
	NSArray *downloadDirs = NSSearchPathForDirectoriesInDomains(NSDownloadsDirectory, NSAllDomainsMask, YES);
	for (NSString *downloadsDirPath in downloadDirs) {
		if ([path hasPrefix:downloadsDirPath]) return YES;
	}

	return NO;
}

static BOOL IsApplicationAtPathRunning(NSString *bundlePath) {
	bundlePath = [bundlePath stringByStandardizingPath];

#if MAC_OS_X_VERSION_MAX_ALLOWED > MAC_OS_X_VERSION_10_5
	// Use the new API on 10.6 or higher to determine if the app is already running
	if (floor(NSAppKitVersionNumber) > NSAppKitVersionNumber10_5) {
		for (NSRunningApplication *runningApplication in [[NSWorkspace sharedWorkspace] runningApplications]) {
			NSString *runningAppBundlePath = [[[runningApplication bundleURL] path] stringByStandardizingPath];
			if ([runningAppBundlePath isEqualToString:bundlePath]) {
				return YES;
			}
		}
		return NO;
	}
#endif
	// Use the shell to determine if the app is already running on systems 10.5 or lower
	NSString *script = [NSString stringWithFormat:@"/bin/ps ax -o comm | /usr/bin/grep %@/ | /usr/bin/grep -v grep >/dev/null", ShellQuotedString(bundlePath)];
	NSTask *task = [NSTask launchedTaskWithLaunchPath:@"/bin/sh" arguments:[NSArray arrayWithObjects:@"-c", script, nil]];
	[task waitUntilExit];

	// If the task terminated with status 0, it means that the final grep produced 1 or more lines of output.
	// Which means that the app is already running
	return [task terminationStatus] == 0;
}

static BOOL IsApplicationAtPathNested(NSString *path) {
	NSString *containingPath = [path stringByDeletingLastPathComponent];

	NSArray *components = [containingPath pathComponents];
	for (NSString *component in components) {
		if ([[component pathExtension] isEqualToString:@"app"]) {
			return YES;
		}
	}

	return NO;
}

static NSString *ContainingDiskImageDevice(NSString *path) {
	NSString *containingPath = [path stringByDeletingLastPathComponent];

	struct statfs fs;
	if (statfs([containingPath fileSystemRepresentation], &fs) || (fs.f_flags & MNT_ROOTFS))
		return nil;

	NSString *device = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:fs.f_mntfromname length:strlen(fs.f_mntfromname)];

	NSTask *hdiutil = [[NSTask alloc] init];
	[hdiutil setLaunchPath:@"/usr/bin/hdiutil"];
	[hdiutil setArguments:[NSArray arrayWithObjects:@"info", @"-plist", nil]];
	[hdiutil setStandardOutput:[NSPipe pipe]];
	[hdiutil launch];
	[hdiutil waitUntilExit];

	NSData *data = [[[hdiutil standardOutput] fileHandleForReading] readDataToEndOfFile];
	NSDictionary *info = nil;
#if MAC_OS_X_VERSION_MAX_ALLOWED > MAC_OS_X_VERSION_10_5
	if (floor(NSAppKitVersionNumber) > NSAppKitVersionNumber10_5) {
		info = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
	}
	else {
#endif
#if MAC_OS_X_VERSION_MIN_REQUIRED < MAC_OS_X_VERSION_10_10
		info = [NSPropertyListSerialization propertyListFromData:data mutabilityOption:NSPropertyListImmutable format:NULL errorDescription:NULL];
#endif
#if MAC_OS_X_VERSION_MAX_ALLOWED > MAC_OS_X_VERSION_10_5
	}
#endif

	if (![info isKindOfClass:[NSDictionary class]]) return nil;

	NSArray *images = (NSArray *)[info objectForKey:@"images"];
	if (![images isKindOfClass:[NSArray class]]) return nil;

	for (NSDictionary *image in images) {
		if (![image isKindOfClass:[NSDictionary class]]) return nil;

		id systemEntities = [image objectForKey:@"system-entities"];
		if (![systemEntities isKindOfClass:[NSArray class]]) return nil;

		for (NSDictionary *systemEntity in systemEntities) {
			if (![systemEntity isKindOfClass:[NSDictionary class]]) return nil;

			NSString *devEntry = [systemEntity objectForKey:@"dev-entry"];
			if (![devEntry isKindOfClass:[NSString class]]) return nil;

			if ([devEntry isEqualToString:device])
				return device;
		}
	}

	return nil;
}

static BOOL Trash(NSString *path) {
	BOOL result = NO;
#if MAC_OS_X_VERSION_MAX_ALLOWED >= MAC_OS_X_VERSION_10_8
	if (floor(NSAppKitVersionNumber) >= NSAppKitVersionNumber10_8) {
		result = [[NSFileManager defaultManager] trashItemAtURL:[NSURL fileURLWithPath:path] resultingItemURL:NULL error:NULL];
	}
#endif
#if MAC_OS_X_VERSION_MIN_REQUIRED < MAC_OS_X_VERSION_10_11
	if (!result) {
		result = [[NSWorkspace sharedWorkspace] performFileOperation:NSWorkspaceRecycleOperation
															  source:[path stringByDeletingLastPathComponent]
														 destination:@""
															   files:[NSArray arrayWithObject:[path lastPathComponent]]
																 tag:NULL];
	}
#endif
	
	// As a last resort try trashing with AppleScript.
	// This allows us to trash the app in macOS Sierra even when the app is running inside
	// an app translocation image.
	if (!result) {
		NSAppleScript *appleScript = [[NSAppleScript alloc] initWithSource:
									  [NSString stringWithFormat:@"\
									   set theFile to POSIX file \"%@\" \n\
									   tell application \"Finder\" \n\
										   move theFile to trash \n\
									   end tell", path]];
		NSDictionary *errorDict = nil;
		NSAppleEventDescriptor *scriptResult = [appleScript executeAndReturnError:&errorDict];
		if (scriptResult == nil) {
			NSLog(@"Trash AppleScript error: %@", errorDict);
		}
		result = (scriptResult != nil);
	}

	if (!result) {
		NSLog(@"ERROR -- Could not trash '%@'", path);
	}

	return result;
}

static BOOL DeleteOrTrash(NSString *path) {
	NSError *error;

	if ([[NSFileManager defaultManager] removeItemAtPath:path error:&error]) {
		return YES;
	}
	else {
		// Don't log warning if on Sierra and running inside App Translocation path
		if (!IsTranslocatedPath(path))
			NSLog(@"WARNING -- Could not delete '%@': %@", path, [error localizedDescription]);
		
		return Trash(path);
	}
}

static BOOL Install(NSString *srcPath, NSString *dstPath) {
	NSFileManager *fm = [NSFileManager defaultManager];
	NSError *error = nil;

	// Copy next to the destination and replace an existing copy only once the new one is verified, so that no failure
	// leaves the Applications folder without the app.
	NSString *temporaryPath = TemporaryPathNextTo(dstPath);
	if (!CopyBundle(srcPath, temporaryPath)) {
		[fm removeItemAtPath:temporaryPath error:NULL]; // It can be partly there
		return NO;
	}

	StripQuarantine(temporaryPath);

	if (!IsCompleteCopy(srcPath, temporaryPath)) {
		[fm removeItemAtPath:temporaryPath error:NULL];
		return NO;
	}

	// If a copy already exists in the Applications folder, put it in the Trash
	if ([fm fileExistsAtPath:dstPath] && !Trash(dstPath)) {
		[fm removeItemAtPath:temporaryPath error:NULL];
		return NO;
	}

	// The old copy is in the Trash now, so a failure keeps the new one where it is.
	if (![fm moveItemAtPath:temporaryPath toPath:dstPath error:&error]) {
		NSLog(@"ERROR -- Could not move '%@' to '%@' (%@)", temporaryPath, dstPath, error);
		return NO;
	}

	return YES;
}

static BOOL CopyBundle(NSString *srcPath, NSString *dstPath) {
	NSFileManager *fm = [NSFileManager defaultManager];
	NSError *error = nil;

	if ([fm copyItemAtPath:srcPath toPath:dstPath error:&error]) {
		return YES;
	}
	else {
		NSLog(@"ERROR -- Could not copy '%@' to '%@' (%@)", srcPath, dstPath, error);
		return NO;
	}
}

static NSString *TemporaryPathNextTo(NSString *dstPath) {
	// Same folder, so the final move is a rename on one volume.
	NSString *name = [NSString stringWithFormat:@".%@.%@.app", [[dstPath lastPathComponent] stringByDeletingPathExtension], [[NSUUID UUID] UUIDString]];
	return [[dstPath stringByDeletingLastPathComponent] stringByAppendingPathComponent:name];
}

static BOOL IsCompleteCopy(NSString *srcPath, NSString *copyPath) {
	NSBundle *source = [NSBundle bundleWithPath:srcPath];
	NSBundle *copy = [NSBundle bundleWithPath:copyPath];
	NSString *executablePath = [copy executablePath];

	BOOL isComplete = (copy != nil
		&& [[copy bundleIdentifier] isEqualToString:[source bundleIdentifier]]
		&& [[[copy infoDictionary] objectForKey:@"CFBundleVersion"] isEqual:[[source infoDictionary] objectForKey:@"CFBundleVersion"]]
		&& executablePath != nil
		&& [[NSFileManager defaultManager] isExecutableFileAtPath:executablePath]);
	if (!isComplete) {
		NSLog(@"ERROR -- The copy at '%@' is incomplete", copyPath);
	}
	return isComplete;
}

static void StripQuarantine(NSString *path) {
	// A copy that keeps the quarantine attribute runs translocated again. Relaunch() clears it too, but only after
	// this process has exited.
	// No /usr/bin/xattr task here: -[NSTask waitUntilExit] runs the run loop, and the timers that come due while the
	// alert was up fire then. One of them is AppKit's check that quits an app whose last window closed (2026.6 build
	// 593 quit halfway through the move that way).
	removexattr([path fileSystemRepresentation], "com.apple.quarantine", XATTR_NOFOLLOW);
	for (NSString *relativePath in [[NSFileManager defaultManager] enumeratorAtPath:path]) {
		removexattr([[path stringByAppendingPathComponent:relativePath] fileSystemRepresentation], "com.apple.quarantine", XATTR_NOFOLLOW);
	}
}

static NSString *ShellQuotedString(NSString *string) {
	return [NSString stringWithFormat:@"'%@'", [string stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
}

static void Relaunch(NSString *destinationPath) {
	// The shell script waits until the original app process terminates.
	// This is done so that the relaunched app opens as the front-most app.
	int pid = [[NSProcessInfo processInfo] processIdentifier];

	// Command run just before running open /final/path
	NSString *preOpenCmd = @"";

	NSString *quotedDestinationPath = ShellQuotedString(destinationPath);

	// OS X >=10.5:
	// Before we launch the new app, clear xattr:com.apple.quarantine to avoid
	// duplicate "scary file from the internet" dialog.
	if (floor(NSAppKitVersionNumber) > NSAppKitVersionNumber10_5) {
		// Add the -r flag on 10.6
		preOpenCmd = [NSString stringWithFormat:@"/usr/bin/xattr -d -r com.apple.quarantine %@", quotedDestinationPath];
	}
	else {
		preOpenCmd = [NSString stringWithFormat:@"/usr/bin/xattr -d com.apple.quarantine %@", quotedDestinationPath];
	}

	NSString *script = [NSString stringWithFormat:@"(while /bin/kill -0 %d >&/dev/null; do /bin/sleep 0.1; done; %@; /usr/bin/open %@) &", pid, preOpenCmd, quotedDestinationPath];

	[NSTask launchedTaskWithLaunchPath:@"/bin/sh" arguments:[NSArray arrayWithObjects:@"-c", script, nil]];
}
