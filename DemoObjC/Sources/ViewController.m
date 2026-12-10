#import "ViewController.h"

#import <AVFoundation/AVFoundation.h>
#import <LJMeet/LJMeet.h>
#import <Photos/Photos.h>
#import <PhotosUI/PhotosUI.h>
#import <ReplayKit/ReplayKit.h>

#import "PeopleSheetViewController.h"
#import "LogSheetViewController.h"
#import "JitsiObjCDemo-Swift.h"

// Self-hosted deployment used by this workspace. Every field is editable, and nothing falls
// back to a public service: clearing the URL simply refuses to connect. The public endpoints
// live on :8443 while Prosody answers as `meet.jitsi` and hosts MUC at `muc.meet.jitsi`
// (see the deployment's config.js).
static NSString *const kDefaultServiceURL = @"wss://tmeeting.maesgroup.com:8443/xmpp-websocket";
static NSString *const kDefaultDomain = @"meet.jitsi";
static NSString *const kDefaultMuc = @"muc.meet.jitsi";
static NSString *const kDefaultRoom = @"2128070663868743682";
static NSString *const kDefaultDisplayName = @"ObjC Guest";

static NSUInteger const kMaxLogLines = 200;
static CGFloat const kTileGap = 8;

/// Must match `PRODUCT_BUNDLE_IDENTIFIER` of the JitsiBroadcastExtension target; the picker
/// uses it to preselect that extension instead of listing every broadcast service.
static NSString *const kBroadcastExtensionBundleID = @"org.jitsi.swift.objc.demo.broadcast";

/// Screen-share wiring shared with the extension (`BroadcastExtension/SampleHandler.swift`
/// hardcodes the same pair). The short socket name matters: with the SDK default
/// ("jitsi-broadcast.sock") the device path is exactly 104 bytes, and the receiver requires
/// `< 104` for `sockaddr_un.sun_path`.
static NSString *const kScreenShareAppGroup = @"group.com.jitsi.meetsdk";
static NSString *const kScreenShareSocketFile = @"js.sock";
/// `ScreenShareReceiver.start` rejects socket paths at or above this many UTF-8 bytes.
static NSUInteger const kMaxScreenShareSocketPath = 104;

/// Meeting clock: `MM:SS`, widening to `HH:MM:SS` only when the room runs past an hour.
static NSString *FormatClock(NSTimeInterval seconds) {
    NSInteger total = (NSInteger)floor(MAX(0, seconds));
    NSInteger hours = total / 3600;
    NSInteger minutes = (total % 3600) / 60;
    NSInteger secs = total % 60;
    if (hours > 0) {
        return [NSString stringWithFormat:@"%ld:%02ld:%02ld", (long)hours, (long)minutes, (long)secs];
    }
    return [NSString stringWithFormat:@"%02ld:%02ld", (long)minutes, (long)secs];
}

static UIImage *SymbolImage(NSString *name) {
    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightSemibold];
    return [UIImage systemImageNamed:name withConfiguration:config];
}


#pragma mark - Broadcast picker

/// Mirrors the SDK's own SwiftUI `ScreenSharePrompt`: iOS has no API to start a broadcast
/// programmatically, so the user has to tap the system control. The desktop track already
/// exists by the time this is shown; frames start as soon as the extension connects.
@interface LJMeetBroadcastPickerController : UIViewController
@end

@implementation LJMeetBroadcastPickerController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"Share your screen";
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    title.textAlignment = NSTextAlignmentCenter;

    UILabel *hint = [[UILabel alloc] init];
    hint.text = @"Tap the broadcast button, then choose Jitsi ObjC Broadcast and tap Start "
                @"Broadcast. The share stops when the broadcast stops; iOS has no API to "
                @"start it for you.";
    hint.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    hint.textColor = [UIColor secondaryLabelColor];
    hint.textAlignment = NSTextAlignmentCenter;
    hint.numberOfLines = 0;

    RPSystemBroadcastPickerView *picker =
        [[RPSystemBroadcastPickerView alloc] initWithFrame:CGRectMake(0, 0, 64, 64)];
    picker.preferredExtension = kBroadcastExtensionBundleID;
    picker.showsMicrophoneButton = NO;
    picker.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [picker.widthAnchor constraintEqualToConstant:64],
        [picker.heightAnchor constraintEqualToConstant:64],
    ]];

    UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem];
    [done setTitle:@"Done" forState:UIControlStateNormal];
    [done addTarget:self action:@selector(closeTapped:) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[title, hint, picker, done]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 18;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:28],
        [stack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-28],
    ]];
}

- (void)closeTapped:(id)sender {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

#pragma mark - Demo controller

@interface ViewController () <JitsiSDKDelegate, UITextFieldDelegate, PHPickerViewControllerDelegate>

// Configuration screen
@property (nonatomic, strong) UIScrollView *configScrollView;
@property (nonatomic, strong) UITextField *serviceURLField;
@property (nonatomic, strong) UITextField *domainField;
@property (nonatomic, strong) UITextField *mucField;
@property (nonatomic, strong) UITextField *tokenField;
@property (nonatomic, strong) UITextField *roomField;
@property (nonatomic, strong) UITextField *displayNameField;
@property (nonatomic, strong) UITextField *passwordField;
@property (nonatomic, strong) UISegmentedControl *transportControl;
@property (nonatomic, strong) UISwitch *autoJoinSwitch;
/// Injects the custom ADM (`SDKConfig.useCustomAudioDevice`). Read at `bootstrap`, so it has
/// to be set before Connect; changing it later needs a relaunch.
@property (nonatomic, strong) UISwitch *customADMSwitch;
@property (nonatomic, strong) UIButton *connectButton;
@property (nonatomic, strong) UIButton *previewJoinButton;
@property (nonatomic, strong) UIButton *disconnectButton;
@property (nonatomic, strong) UIStackView *connectedButtonsRow;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UITextView *logView;

// Prejoin screen: full-screen self-view with the join controls, no configuration chrome.
@property (nonatomic, strong) UIView *prejoinView;
@property (nonatomic, strong) UIButton *prejoinBackButton;
@property (nonatomic, strong) UILabel *prejoinRoomLabel;
@property (nonatomic, strong) UILabel *prejoinNameLabel;
@property (nonatomic, strong) UILabel *prejoinHintLabel;
@property (nonatomic, strong) UIView *prejoinCanvasHost;
@property (nonatomic, strong) UIStackView *prejoinControls;
@property (nonatomic, strong) UIButton *prejoinMicButton;
@property (nonatomic, strong) UILabel *prejoinMicCaption;
@property (nonatomic, strong) UIButton *prejoinCameraButton;
@property (nonatomic, strong) UILabel *prejoinCameraCaption;
@property (nonatomic, strong) UIButton *prejoinFlipButton;
@property (nonatomic, strong) UILabel *prejoinFlipCaption;
@property (nonatomic, strong) UIButton *prejoinJoinButton;

// Meeting screen: gallery grid between a top bar and the control bar.
@property (nonatomic, strong) UIView *meetingView;
@property (nonatomic, strong) UILabel *meetingRoomLabel;
@property (nonatomic, strong) UILabel *meetingSubtitleLabel;
@property (nonatomic, strong) UILabel *meetingTimerLabel;
@property (nonatomic, strong) UIView *gridContainer;
@property (nonatomic, strong) UIButton *meetingLogsButton;
@property (nonatomic, strong) UIButton *meetingPeopleButton;
@property (nonatomic, strong) UIButton *micButton;
@property (nonatomic, strong) UILabel *micCaption;
@property (nonatomic, strong) UIButton *cameraButton;
@property (nonatomic, strong) UILabel *cameraCaption;
@property (nonatomic, strong) UIButton *flipButton;
@property (nonatomic, strong) UILabel *flipCaption;
@property (nonatomic, strong) UIButton *routeButton;
@property (nonatomic, strong) UILabel *routeCaption;
@property (nonatomic, strong) UIButton *leaveButton;
@property (nonatomic, strong) UIButton *recordButton;
@property (nonatomic, strong) UILabel *recordCaption;
/// True between tapping Record and the SDK completion, so a double tap cannot start twice.
@property (nonatomic, assign) BOOL recordingTransitioning;
/// `JITSI_DEMO_RECORD_SECONDS=N` records for N seconds after joining, then stops. Used for
/// unattended device verification of the file/audio path.
@property (nonatomic, assign) NSInteger autoRecordSeconds;
@property (nonatomic, assign) BOOL didStartAutoRecord;
@property (nonatomic, strong) UIButton *screenButton;
@property (nonatomic, strong) UILabel *screenCaption;
/// `JITSI_DEMO_SCREEN_SECONDS=N` records the screen (ReplayKit) for N seconds after joining.
/// Device-only path: the simulator has no screen capture, so this must run on hardware.
@property (nonatomic, assign) NSInteger autoScreenSeconds;
@property (nonatomic, assign) BOOL didStartAutoScreen;
@property (nonatomic, strong) NSTimer *meetingTimer;

// Gallery tiles: `tileOrder` drives placement, the local tile host is created once.
@property (nonatomic, strong) UIView *localTileHost;
@property (nonatomic, strong) NSMutableArray<NSString *> *tileOrder;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIView *> *tileHosts;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIView *> *tileViews;
@property (nonatomic, strong) UIView *localCanvasView;

// Prepared-room bookkeeping.
@property (nonatomic, copy) NSString *preparedRoom;
@property (nonatomic, copy) NSString *preparedName;
@property (nonatomic, assign) BOOL isPreviewPrepared;
/// True while permissions/prepare are in flight, so Join cannot start a second preview.
@property (nonatomic, assign) BOOL previewPreparing;
/// Set when Join was tapped before the preview existed; the prepare completion joins then.
@property (nonatomic, assign) BOOL joinAfterPreview;
@property (nonatomic, assign) BOOL wantAudioOn;
@property (nonatomic, assign) BOOL wantVideoOn;

@property (nonatomic, strong) PeopleSheetViewController *peopleSheet;
@property (nonatomic, strong) LogSheetViewController *logSheet;

@property (nonatomic, assign) BOOL bootstrapped;
/// Launch environment (`JITSI_DEMO_*`) drives the same buttons, so the connect → join path
/// can be exercised from `simctl launch` without tapping.
@property (nonatomic, assign) BOOL autoJoinRequested;
@property (nonatomic, assign) BOOL didAutoJoin;
@property (nonatomic, assign) BOOL unmuteAfterJoin;
@property (nonatomic, assign) BOOL didUnmuteAfterJoin;
/// `JITSI_DEMO_AUDIO_ROUTE=receiver|speaker` requests that built-in route after joining.
@property (nonatomic, assign) JitsiAudioOutputRoute audioRouteAfterJoin;
@property (nonatomic, assign) BOOL didApplyAudioRoute;
/// `JITSI_DEMO_SHEET=people|logs` opens that sheet after joining, so captures do not need taps.
@property (nonatomic, copy) NSString *sheetAfterJoin;
@property (nonatomic, assign) BOOL didOpenSheet;
/// `JITSI_DEMO_AUTO_LEAVE=1` taps Leave shortly after joining to capture the return path.
@property (nonatomic, assign) BOOL autoLeaveAfterJoin;
/// `JITSI_DEMO_MERGE_SCREEN=1` asks the SDK to draw a remote screen share inside the
/// participant's camera canvas; the default gives the share its own canvas.
@property (nonatomic, assign) BOOL mergeScreenRequested;
@property (nonatomic, assign) BOOL didAutoLeave;
/// `JITSI_DEMO_BACKGROUND=blur` turns the default blur on shortly after joining, so the
/// native frame path can be exercised from `simctl launch` without tapping.
@property (nonatomic, assign) BOOL autoBackgroundBlur;
@property (nonatomic, assign) BOOL didApplyAutoBackground;
@property (nonatomic, strong) UIButton *backgroundButton;

// Screen share: the desktop track is created by the SDK, frames arrive from the broadcast
// extension. True between the tap and the SDK completion so a double tap cannot start twice.
@property (nonatomic, strong) UIButton *screenShareButton;
@property (nonatomic, assign) BOOL screenShareTransitioning;
/// Presented instructions + system broadcast picker; kept so it can be dismissed on leave.
@property (nonatomic, strong) LJMeetBroadcastPickerController *broadcastPickerController;
/// `JITSI_DEMO_SCREEN_SHARE=1` starts the share after joining, so the API path can be driven
/// from `simctl`/`devicectl` (the system broadcast still needs a device and a user tap).
@property (nonatomic, assign) BOOL autoScreenShareRequested;
@property (nonatomic, assign) BOOL didStartAutoScreenShare;

@property (nonatomic, assign) NSInteger index;

@end

@implementation ViewController

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"LJMeet · ObjC";
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    [JitsiSDK shared].delegate = self;
    // Must run before the first share: the receiver binds this socket when
    // `startScreenShareWithCompletion:` runs.
    [LJMeetScreenShareConfig configureWithAppGroup:kScreenShareAppGroup
                                    socketFileName:kScreenShareSocketFile
                                  extensionBundleID:kBroadcastExtensionBundleID];
    // `fit` letterboxes inside every 16:9 tile: whole frame, no crop, no stretch.
    JitsiSDK *sdk = [JitsiSDK shared];
    sdk.defaultCanvasStyle.fillMode = JitsiCanvasFillModeFit;
    sdk.defaultCanvasStyle.nameFontSize = 12;
    // The self-view gets its own look; remote tiles keep the default style.
    JitsiCanvasStyle *localStyle = [JitsiCanvasStyle defaultStyle];
    localStyle.fillMode = JitsiCanvasFillModeFit;
    localStyle.avatarSize = 72;
    localStyle.avatarPosition = @"topTrailing";
    localStyle.nameFontSize = 15;
    [sdk setCanvasStyle:localStyle forParticipant:@"local"];

    self.wantAudioOn = YES;
    self.wantVideoOn = YES;
    self.tileOrder = [NSMutableArray array];
    self.tileHosts = [NSMutableDictionary dictionary];
    self.tileViews = [NSMutableDictionary dictionary];

    [self buildConfigurationScreen];
    [self buildPrejoinScreen];
    [self buildMeetingScreen];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appDidBecomeActive)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appDidEnterBackground)
                                                 name:UIApplicationDidEnterBackgroundNotification
                                               object:nil];

    [self refreshUI];
    [self appendLog:@"Ready. Edit the server fields and tap Connect."];
    [self applyLaunchEnvironment];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutVideoGrid];
}

- (void)applyLaunchEnvironment {
    NSDictionary<NSString *, NSString *> *env = NSProcessInfo.processInfo.environment;
    if (env[@"JITSI_DEMO_URL"].length > 0) { self.serviceURLField.text = env[@"JITSI_DEMO_URL"]; }
    if (env[@"JITSI_DEMO_DOMAIN"].length > 0) { self.domainField.text = env[@"JITSI_DEMO_DOMAIN"]; }
    if (env[@"JITSI_DEMO_MUC"].length > 0) { self.mucField.text = env[@"JITSI_DEMO_MUC"]; }
    if (env[@"JITSI_DEMO_TOKEN"].length > 0) { self.tokenField.text = env[@"JITSI_DEMO_TOKEN"]; }
    if (env[@"JITSI_DEMO_TRANSPORT"].length > 0) {
        NSInteger index = [self transportIndexForValue:env[@"JITSI_DEMO_TRANSPORT"]];
        if (index != NSNotFound) {
            self.transportControl.selectedSegmentIndex = index;
        }
    }
    if (env[@"JITSI_DEMO_ROOM"].length > 0) {
        self.roomField.text = env[@"JITSI_DEMO_ROOM"];
        [self rememberRoom];
    }
    if (env[@"JITSI_DEMO_NAME"].length > 0) { self.displayNameField.text = env[@"JITSI_DEMO_NAME"]; }
    if (env[@"JITSI_DEMO_AUDIO"] != nil) {
        self.wantAudioOn = [env[@"JITSI_DEMO_AUDIO"] isEqualToString:@"1"];
    }
    if (env[@"JITSI_DEMO_VIDEO"] != nil) {
        self.wantVideoOn = [env[@"JITSI_DEMO_VIDEO"] isEqualToString:@"1"];
    }
    self.autoJoinRequested = [env[@"JITSI_DEMO_AUTO_JOIN"] isEqualToString:@"1"];
    self.unmuteAfterJoin = [env[@"JITSI_DEMO_UNMUTE_AFTER_JOIN"] isEqualToString:@"1"];
    if (env[@"JITSI_DEMO_AUDIO_ROUTE"].length > 0) {
        self.audioRouteAfterJoin = [JitsiAudioOutputRoutes routeNamed:env[@"JITSI_DEMO_AUDIO_ROUTE"]];
    }
    if (env[@"JITSI_DEMO_CUSTOM_ADM"] != nil) {
        self.customADMSwitch.on = [env[@"JITSI_DEMO_CUSTOM_ADM"] isEqualToString:@"1"];
    }
    if (env[@"JITSI_DEMO_RECORD_SECONDS"].length > 0) {
        self.autoRecordSeconds = [env[@"JITSI_DEMO_RECORD_SECONDS"] integerValue];
    }
    if (env[@"JITSI_DEMO_SCREEN_SECONDS"].length > 0) {
        self.autoScreenSeconds = [env[@"JITSI_DEMO_SCREEN_SECONDS"] integerValue];
    }
    self.autoScreenShareRequested = [env[@"JITSI_DEMO_SCREEN_SHARE"] isEqualToString:@"1"];
    if (env[@"JITSI_DEMO_SHEET"].length > 0) {
        self.sheetAfterJoin = env[@"JITSI_DEMO_SHEET"];
    }
    self.autoLeaveAfterJoin = [env[@"JITSI_DEMO_AUTO_LEAVE"] isEqualToString:@"1"];
    self.mergeScreenRequested = [env[@"JITSI_DEMO_MERGE_SCREEN"] isEqualToString:@"1"];
    self.autoBackgroundBlur = [env[@"JITSI_DEMO_BACKGROUND"] isEqualToString:@"blur"];
    if ([env[@"JITSI_DEMO_AUTO_CONNECT"] isEqualToString:@"1"]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self connectTapped:nil]; });
    }
}

#pragma mark - Configuration screen

- (void)buildConfigurationScreen {
    UIScrollView *scrollView = [[UIScrollView alloc] init];
    scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    scrollView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.view addSubview:scrollView];
    self.configScrollView = scrollView;

    UIStackView *root = [[UIStackView alloc] init];
    root.translatesAutoresizingMaskIntoConstraints = NO;
    root.axis = UILayoutConstraintAxisVertical;
    root.spacing = 12;
    root.alignment = UIStackViewAlignmentFill;
    [scrollView addSubview:root];

    [NSLayoutConstraint activateConstraints:@[
        [scrollView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [root.topAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.topAnchor constant:16],
        [root.leadingAnchor constraintEqualToAnchor:scrollView.frameLayoutGuide.leadingAnchor constant:16],
        [root.trailingAnchor constraintEqualToAnchor:scrollView.frameLayoutGuide.trailingAnchor constant:-16],
        [root.bottomAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.bottomAnchor constant:-24],
    ]];

    [root addArrangedSubview:[self sectionLabel:@"1. Connection"]];
    self.serviceURLField = [self fieldRowIn:root
                                        title:@"Service URL (wss/bosh)"
                                  placeholder:kDefaultServiceURL
                                         text:kDefaultServiceURL];
    self.serviceURLField.keyboardType = UIKeyboardTypeURL;
    self.serviceURLField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.serviceURLField.autocorrectionType = UITextAutocorrectionTypeNo;
    self.domainField = [self fieldRowIn:root
                                  title:@"XMPP domain"
                            placeholder:kDefaultDomain
                                   text:kDefaultDomain];
    self.domainField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.domainField.autocorrectionType = UITextAutocorrectionTypeNo;
    self.mucField = [self fieldRowIn:root
                               title:@"MUC"
                         placeholder:kDefaultMuc
                                text:kDefaultMuc];
    self.mucField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.mucField.autocorrectionType = UITextAutocorrectionTypeNo;
    self.tokenField = [self fieldRowIn:root
                                 title:@"JWT (optional)"
                           placeholder:@"required only by authenticated deployments"
                                  text:@""];
    self.tokenField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.tokenField.autocorrectionType = UITextAutocorrectionTypeNo;

    self.transportControl = [self segmentedRowIn:root
                                           title:@"Transport"
                                           items:@[@"Auto (race both)", @"BOSH", @"WebSocket"]];

    self.connectButton = [self buttonRowIn:root
                                     title:@"Connect"
                                    action:@selector(connectTapped:)
                                 prominent:YES];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.statusLabel.textColor = [UIColor secondaryLabelColor];
    self.statusLabel.text = @"Disconnected";
    [root addArrangedSubview:self.statusLabel];

    [root addArrangedSubview:[self sectionLabel:@"2. Room"]];
    self.roomField = [self fieldRowIn:root
                                title:@"Room"
                          placeholder:kDefaultRoom
                                 text:kDefaultRoom];
    self.roomField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.roomField.autocorrectionType = UITextAutocorrectionTypeNo;
    // Remember the last room actually used: `kDefaultRoom` is a test room, and a relaunch
    // (or leaving and connecting again) must not silently drag the device back into it.
    // A launch env room still overwrites this in `applyLaunchEnvironment`.
    NSString *savedRoom = [[NSUserDefaults standardUserDefaults] stringForKey:@"demoRoom"];
    if (savedRoom.length > 0) { self.roomField.text = savedRoom; }
    self.displayNameField = [self fieldRowIn:root
                                       title:@"Display name"
                                 placeholder:kDefaultDisplayName
                                        text:kDefaultDisplayName];
    self.passwordField = [self fieldRowIn:root
                                    title:@"Room password (optional)"
                              placeholder:@"leave empty for open rooms"
                                     text:@""];
    self.passwordField.secureTextEntry = YES;

    self.autoJoinSwitch = [self switchRowIn:root
                                      title:@"Auto-join after the preview is ready"
                                       isOn:NO];

    self.customADMSwitch = [self switchRowIn:root
                                        title:@"Custom audio device (VoiceProcessingIO)"
                                         isOn:NO];

    self.previewJoinButton = [self buttonRowIn:root
                                         title:@"Preview & join"
                                        action:@selector(joinTapped:)
                                     prominent:YES];

    self.connectedButtonsRow = [[UIStackView alloc] init];
    self.connectedButtonsRow.axis = UILayoutConstraintAxisHorizontal;
    self.connectedButtonsRow.spacing = 12;
    self.connectedButtonsRow.distribution = UIStackViewDistributionFillEqually;
    self.connectedButtonsRow.hidden = YES;
    [root addArrangedSubview:self.connectedButtonsRow];
    self.disconnectButton = [self buttonIn:self.connectedButtonsRow
                                     title:@"Disconnect"
                                    action:@selector(disconnectTapped:)
                                 prominent:NO];

    [root addArrangedSubview:[self sectionLabel:@"Log"]];

    self.logView = [[UITextView alloc] init];
    self.logView.editable = NO;
    self.logView.selectable = YES;
    self.logView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.logView.backgroundColor = [UIColor secondarySystemBackgroundColor];
    self.logView.layer.cornerRadius = 8;
    self.logView.textContainerInset = UIEdgeInsetsMake(8, 8, 8, 8);
    self.logView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.logView.heightAnchor constraintEqualToConstant:260].active = YES;
    [root addArrangedSubview:self.logView];
}

#pragma mark - Prejoin screen

- (void)buildPrejoinScreen {
    UIView *prejoin = [[UIView alloc] init];
    prejoin.backgroundColor = [UIColor blackColor];
    prejoin.translatesAutoresizingMaskIntoConstraints = NO;
    prejoin.hidden = YES;
    [self.view addSubview:prejoin];
    self.prejoinView = prejoin;

    UIButton *back = [UIButton buttonWithType:UIButtonTypeSystem];
    [back setImage:SymbolImage(@"chevron.left") forState:UIControlStateNormal];
    back.tintColor = [UIColor whiteColor];
    back.backgroundColor = [UIColor colorWithWhite:1 alpha:0.16];
    back.layer.cornerRadius = 20;
    back.translatesAutoresizingMaskIntoConstraints = NO;
    [back addTarget:self action:@selector(prejoinBackTapped:) forControlEvents:UIControlEventTouchUpInside];
    [prejoin addSubview:back];
    self.prejoinBackButton = back;

    UILabel *room = [[UILabel alloc] init];
    room.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
    room.textColor = [UIColor whiteColor];
    room.textAlignment = NSTextAlignmentCenter;
    room.lineBreakMode = NSLineBreakByTruncatingTail;
    room.translatesAutoresizingMaskIntoConstraints = NO;
    [prejoin addSubview:room];
    self.prejoinRoomLabel = room;

    UILabel *name = [[UILabel alloc] init];
    name.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    name.textColor = [UIColor colorWithWhite:1 alpha:0.7];
    name.textAlignment = NSTextAlignmentCenter;
    name.translatesAutoresizingMaskIntoConstraints = NO;
    [prejoin addSubview:name];
    self.prejoinNameLabel = name;

    UIView *canvasHost = [self canvasHostView];
    // The self-view is black on a camera-less simulator, so outline the 16:9 box.
    canvasHost.layer.borderWidth = 1;
    canvasHost.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.12].CGColor;
    [prejoin addSubview:canvasHost];
    self.prejoinCanvasHost = canvasHost;

    UILabel *hint = [[UILabel alloc] init];
    hint.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    hint.textColor = [UIColor colorWithWhite:1 alpha:0.6];
    hint.numberOfLines = 0;
    hint.textAlignment = NSTextAlignmentCenter;
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    [prejoin addSubview:hint];
    self.prejoinHintLabel = hint;

    self.prejoinMicButton = [self circularButtonWithImage:@"mic.fill"
                                                   action:@selector(toggleAudioTapped:)];
    UILabel *micCaption = [self captionLabel:@"Mute"];
    self.prejoinMicCaption = micCaption;
    self.prejoinCameraButton = [self circularButtonWithImage:@"video.fill"
                                                      action:@selector(toggleVideoTapped:)];
    UILabel *cameraCaption = [self captionLabel:@"Camera"];
    self.prejoinCameraCaption = cameraCaption;
    self.prejoinFlipButton = [self circularButtonWithImage:@"arrow.triangle.2.circlepath"
                                                    action:@selector(switchCameraTapped:)];
    UILabel *flipCaption = [self captionLabel:@"Flip"];
    self.prejoinFlipCaption = flipCaption;

    self.prejoinControls = [self controlRowWithItems:@[
        [self controlItemWithButton:self.prejoinMicButton caption:micCaption],
        [self controlItemWithButton:self.prejoinCameraButton caption:cameraCaption],
        [self controlItemWithButton:self.prejoinFlipButton caption:flipCaption],
    ]];
    [prejoin addSubview:self.prejoinControls];

    UIButton *join = [UIButton buttonWithType:UIButtonTypeSystem];
    [join setTitle:@"Join now" forState:UIControlStateNormal];
    join.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    [join setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    join.backgroundColor = [UIColor systemGreenColor];
    join.layer.cornerRadius = 26;
    join.translatesAutoresizingMaskIntoConstraints = NO;
    [join addTarget:self action:@selector(joinTapped:) forControlEvents:UIControlEventTouchUpInside];
    [prejoin addSubview:join];
    self.prejoinJoinButton = join;

    UILayoutGuide *safe = prejoin.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [prejoin.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [prejoin.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [prejoin.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [prejoin.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [back.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [back.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [back.widthAnchor constraintEqualToConstant:40],
        [back.heightAnchor constraintEqualToConstant:40],

        [room.topAnchor constraintEqualToAnchor:safe.topAnchor constant:14],
        [room.centerXAnchor constraintEqualToAnchor:prejoin.centerXAnchor],
        [room.leadingAnchor constraintGreaterThanOrEqualToAnchor:back.trailingAnchor constant:8],
        [room.trailingAnchor constraintLessThanOrEqualToAnchor:safe.trailingAnchor constant:-16],

        [name.topAnchor constraintEqualToAnchor:room.bottomAnchor constant:4],
        [name.centerXAnchor constraintEqualToAnchor:prejoin.centerXAnchor],
        [name.leadingAnchor constraintGreaterThanOrEqualToAnchor:safe.leadingAnchor constant:16],
        [name.trailingAnchor constraintLessThanOrEqualToAnchor:safe.trailingAnchor constant:-16],

        [canvasHost.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:22],
        [canvasHost.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20],
        [canvasHost.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],

        [hint.topAnchor constraintEqualToAnchor:canvasHost.bottomAnchor constant:14],
        [hint.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20],
        [hint.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],

        [self.prejoinControls.centerXAnchor constraintEqualToAnchor:prejoin.centerXAnchor],
        [self.prejoinControls.topAnchor constraintGreaterThanOrEqualToAnchor:hint.bottomAnchor constant:12],
        [self.prejoinControls.bottomAnchor constraintEqualToAnchor:join.topAnchor constant:-20],

        [join.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20],
        [join.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],
        [join.heightAnchor constraintEqualToConstant:52],
        [join.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-12],
    ]];
}

#pragma mark - Meeting screen

- (void)buildMeetingScreen {
    UIView *meeting = [[UIView alloc] init];
    meeting.backgroundColor = [UIColor blackColor];
    meeting.translatesAutoresizingMaskIntoConstraints = NO;
    meeting.hidden = YES;
    [self.view addSubview:meeting];
    self.meetingView = meeting;

    UILabel *roomLabel = [[UILabel alloc] init];
    roomLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    roomLabel.textColor = [UIColor whiteColor];
    roomLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.meetingRoomLabel = roomLabel;

    UILabel *subtitle = [[UILabel alloc] init];
    subtitle.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    subtitle.textColor = [UIColor colorWithWhite:1 alpha:0.7];
    subtitle.lineBreakMode = NSLineBreakByTruncatingTail;
    self.meetingSubtitleLabel = subtitle;

    UIStackView *leading = [[UIStackView alloc] initWithArrangedSubviews:@[roomLabel, subtitle]];
    leading.axis = UILayoutConstraintAxisVertical;
    leading.spacing = 2;
    leading.alignment = UIStackViewAlignmentLeading;

    UILabel *timer = [[UILabel alloc] init];
    timer.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    timer.textColor = [UIColor colorWithWhite:1 alpha:0.85];
    timer.textAlignment = NSTextAlignmentRight;
    [timer setContentCompressionResistancePriority:UILayoutPriorityRequired
                                           forAxis:UILayoutConstraintAxisHorizontal];
    self.meetingTimerLabel = timer;

    UIButton *logs = [self chromeButtonWithImage:@"doc.text.fill" action:@selector(logsTapped:)];
    self.meetingLogsButton = logs;
    UIButton *people = [self chromeButtonWithImage:@"person.2.fill" action:@selector(peopleTapped:)];
    self.meetingPeopleButton = people;
    // Virtual background: off / blur / a picture from the library. Native frame processing,
    // so nothing in the room or in the SDP changes when it is switched.
    UIButton *background = [self chromeButtonWithImage:@"person.crop.rectangle"
                                                action:@selector(backgroundTapped:)];
    self.backgroundButton = background;
    // Screen share: `startScreenShare` creates the desktop track, the broadcast picker is how
    // iOS lets the user feed it frames.
    self.screenShareButton = [self chromeButtonWithImage:@"rectangle.on.rectangle"
                                                  action:@selector(shareScreenTapped:)];
    self.screenShareButton.accessibilityLabel = @"Share screen";
    self.screenShareButton.accessibilityIdentifier = @"screenShareButton";

    UIStackView *trailing =
        [[UIStackView alloc] initWithArrangedSubviews:@[timer, self.screenShareButton, background, logs, people]];
    trailing.axis = UILayoutConstraintAxisHorizontal;
    trailing.spacing = 8;
    trailing.alignment = UIStackViewAlignmentCenter;

    UIStackView *topBar = [[UIStackView alloc] initWithArrangedSubviews:@[leading, trailing]];
    topBar.axis = UILayoutConstraintAxisHorizontal;
    topBar.alignment = UIStackViewAlignmentCenter;
    topBar.spacing = 12;
    topBar.translatesAutoresizingMaskIntoConstraints = NO;
    [meeting addSubview:topBar];

    UIView *grid = [[UIView alloc] init];
    grid.backgroundColor = [UIColor blackColor];
    grid.clipsToBounds = YES;
    grid.translatesAutoresizingMaskIntoConstraints = NO;
    [meeting addSubview:grid];
    self.gridContainer = grid;

    UIView *localTile = [[UIView alloc] init];
    localTile.backgroundColor = [UIColor blackColor];
    localTile.layer.cornerRadius = 10;
    localTile.layer.borderWidth = 1;
    localTile.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.08].CGColor;
    localTile.clipsToBounds = YES;
    [grid addSubview:localTile];
    self.localTileHost = localTile;

    self.micButton = [self circularButtonWithImage:@"mic.fill" action:@selector(toggleAudioTapped:)];
    self.micCaption = [self captionLabel:@"Mute"];
    self.cameraButton = [self circularButtonWithImage:@"video.fill" action:@selector(toggleVideoTapped:)];
    self.cameraCaption = [self captionLabel:@"Camera"];
    self.flipButton = [self circularButtonWithImage:@"arrow.triangle.2.circlepath"
                                             action:@selector(switchCameraTapped:)];
    self.flipCaption = [self captionLabel:@"Flip"];
    self.routeButton = [self circularButtonWithImage:@"speaker.wave.2.fill"
                                              action:@selector(toggleAudioRouteTapped:)];
    self.routeCaption = [self captionLabel:@"Audio"];
    self.recordButton = [self circularButtonWithImage:@"record.circle"
                                               action:@selector(toggleRecordingTapped:)];
    self.recordCaption = [self captionLabel:@"Record"];
    self.screenButton = [self circularButtonWithImage:@"viewfinder"
                                               action:@selector(toggleScreenRecordingTapped:)];
    self.screenCaption = [self captionLabel:@"Screen"];
    self.leaveButton = [self circularButtonWithImage:@"phone.down.fill" action:@selector(leaveTapped:)];
    self.leaveButton.backgroundColor = [UIColor systemRedColor];
    self.leaveButton.tintColor = [UIColor whiteColor];
    UILabel *leaveCaption = [self captionLabel:@"Leave"];

    UIStackView *controls = [self controlRowWithItems:@[
        [self controlItemWithButton:self.micButton caption:self.micCaption],
        [self controlItemWithButton:self.cameraButton caption:self.cameraCaption],
        [self controlItemWithButton:self.flipButton caption:self.flipCaption],
        [self controlItemWithButton:self.routeButton caption:self.routeCaption],
        [self controlItemWithButton:self.recordButton caption:self.recordCaption],
        [self controlItemWithButton:self.screenButton caption:self.screenCaption],
        [self controlItemWithButton:self.leaveButton caption:leaveCaption],
    ]];
    controls.distribution = UIStackViewDistributionFillEqually;
    [meeting addSubview:controls];

    UILayoutGuide *safe = meeting.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [meeting.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [meeting.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [meeting.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [meeting.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [topBar.topAnchor constraintEqualToAnchor:safe.topAnchor constant:4],
        [topBar.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [topBar.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [topBar.heightAnchor constraintEqualToConstant:52],

        [grid.topAnchor constraintEqualToAnchor:topBar.bottomAnchor constant:4],
        [grid.leadingAnchor constraintEqualToAnchor:meeting.leadingAnchor constant:8],
        [grid.trailingAnchor constraintEqualToAnchor:meeting.trailingAnchor constant:-8],
        [grid.bottomAnchor constraintEqualToAnchor:controls.topAnchor constant:-8],

        [controls.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],
        [controls.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8],
        [controls.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-6],
        [controls.heightAnchor constraintEqualToConstant:76],
    ]];
}

#pragma mark - UI building blocks

- (UIView *)canvasHostView {
    UIView *host = [[UIView alloc] init];
    host.backgroundColor = [UIColor blackColor];
    host.clipsToBounds = YES;
    host.layer.cornerRadius = 12;
    host.translatesAutoresizingMaskIntoConstraints = NO;
    [[host.heightAnchor constraintEqualToAnchor:host.widthAnchor multiplier:9.0 / 16.0] setActive:YES];
    return host;
}

- (UIButton *)circularButtonWithImage:(NSString *)image action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setImage:SymbolImage(image) forState:UIControlStateNormal];
    button.tintColor = [UIColor whiteColor];
    button.backgroundColor = [UIColor colorWithWhite:1 alpha:0.16];
    button.layer.cornerRadius = 26;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button.widthAnchor constraintEqualToConstant:52].active = YES;
    [button.heightAnchor constraintEqualToConstant:52].active = YES;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UIButton *)chromeButtonWithImage:(NSString *)image action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setImage:SymbolImage(image) forState:UIControlStateNormal];
    button.tintColor = [UIColor whiteColor];
    button.backgroundColor = [UIColor colorWithWhite:1 alpha:0.16];
    button.layer.cornerRadius = 18;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button.widthAnchor constraintEqualToConstant:36].active = YES;
    [button.heightAnchor constraintEqualToConstant:36].active = YES;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UILabel *)captionLabel:(NSString *)text {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont systemFontOfSize:10 weight:UIFontWeightMedium];
    label.textColor = [UIColor colorWithWhite:1 alpha:0.7];
    label.textAlignment = NSTextAlignmentCenter;
    return label;
}

- (UIStackView *)controlItemWithButton:(UIButton *)button caption:(UILabel *)caption {
    UIStackView *item = [[UIStackView alloc] initWithArrangedSubviews:@[button, caption]];
    item.axis = UILayoutConstraintAxisVertical;
    item.alignment = UIStackViewAlignmentCenter;
    item.spacing = 6;
    return item;
}

- (UIStackView *)controlRowWithItems:(NSArray<UIView *> *)items {
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:items];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentTop;
    row.spacing = 24;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    return row;
}

#pragma mark - Gallery

/// Pins a canvas view to a tile. Removing the view later releases these constraints with
/// it, so the local canvas moves between the prejoin and meeting hosts as one view.
- (void)attachCanvasView:(UIView *)canvasView toHost:(UIView *)host {
    if (!canvasView || !host) { return; }
    if (canvasView.superview == host) { return; }
    [canvasView removeFromSuperview];
    canvasView.translatesAutoresizingMaskIntoConstraints = NO;
    [host addSubview:canvasView];
    [NSLayoutConstraint activateConstraints:@[
        [canvasView.topAnchor constraintEqualToAnchor:host.topAnchor],
        [canvasView.leadingAnchor constraintEqualToAnchor:host.leadingAnchor],
        [canvasView.trailingAnchor constraintEqualToAnchor:host.trailingAnchor],
        [canvasView.bottomAnchor constraintEqualToAnchor:host.bottomAnchor],
    ]];
}

- (void)attachLocalCanvasToHost:(UIView *)host {
    UIView *canvasView = [JitsiSDK shared].localCanvasView;
    if (!canvasView || !host) { return; }
    self.localCanvasView = canvasView;
    [self attachCanvasView:canvasView toHost:host];
}

- (void)detachLocalCanvas {
    [self.localCanvasView removeFromSuperview];
    self.localCanvasView = nil;
}

- (void)addRemoteTile:(UIView *)canvasView participantID:(NSString *)participantID {
    if (!canvasView || participantID.length == 0) { return; }
    // A rejoin redelivers a canvas without a matching leave; drop the stale tile first.
    [self removeRemoteTile:participantID];

    UIView *host = [[UIView alloc] init];
    host.backgroundColor = [UIColor blackColor];
    host.layer.cornerRadius = 10;
    host.layer.borderWidth = 1;
    host.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.08].CGColor;
    host.clipsToBounds = YES;
    [self.gridContainer addSubview:host];
    [self attachCanvasView:canvasView toHost:host];

    self.tileHosts[participantID] = host;
    self.tileViews[participantID] = canvasView;
    if (![self.tileOrder containsObject:participantID]) {
        [self.tileOrder addObject:participantID];
    }
    [self layoutVideoGrid];
}

- (void)removeRemoteTile:(NSString *)participantID {
    UIView *host = self.tileHosts[participantID];
    if (!host) { return; }
    [self.tileViews[participantID] removeFromSuperview];
    [host removeFromSuperview];
    [self.tileHosts removeObjectForKey:participantID];
    [self.tileViews removeObjectForKey:participantID];
    [self.tileOrder removeObject:participantID];
    [self layoutVideoGrid];
}

- (void)resetTiles {
    for (NSString *participantID in [self.tileHosts.allKeys copy]) {
        [self removeRemoteTile:participantID];
    }
    [self.tileOrder removeAllObjects];
    [self detachLocalCanvas];
}

/// Fewest columns of 16:9 tiles that fit, rows centred. The tile is 16:9 and the canvas
/// renders with `.fit`, so the picture is never stretched or cropped.
- (void)layoutVideoGrid {
    if (self.meetingView.hidden) { return; }
    NSArray<NSString *> *identifiers = [self.tileOrder copy];
    NSUInteger count = identifiers.count;
    CGRect bounds = self.gridContainer.bounds;
    if (count == 0 || bounds.size.width <= 0 || bounds.size.height <= 0) { return; }

    CGFloat inset = 2;
    CGFloat availableWidth = bounds.size.width - 2 * inset;
    CGFloat availableHeight = bounds.size.height - 2 * inset;

    NSUInteger columns = count;
    CGFloat tileWidth = 0;
    for (NSUInteger candidate = 1; candidate <= count; candidate++) {
        CGFloat width = (availableWidth - (candidate - 1) * kTileGap) / candidate;
        if (width <= 0) { continue; }
        CGFloat height = width * 9.0 / 16.0;
        NSUInteger rows = (count + candidate - 1) / candidate;
        CGFloat totalHeight = rows * height + (rows - 1) * kTileGap;
        if (totalHeight <= availableHeight) {
            columns = candidate;
            tileWidth = width;
            break;
        }
    }
    if (tileWidth <= 0) {
        columns = count;
        tileWidth = (availableWidth - (count - 1) * kTileGap) / count;
    }

    CGFloat tileHeight = tileWidth * 9.0 / 16.0;
    NSUInteger rows = (count + columns - 1) / columns;
    CGFloat totalHeight = rows * tileHeight + (rows - 1) * kTileGap;
    CGFloat originY = inset + MAX(0, (availableHeight - totalHeight) / 2);

    for (NSUInteger index = 0; index < count; index++) {
        NSUInteger row = index / columns;
        NSUInteger column = index % columns;
        NSUInteger itemsInRow = MIN(columns, count - row * columns);
        CGFloat rowWidth = itemsInRow * tileWidth + (itemsInRow - 1) * kTileGap;
        CGFloat originX = (bounds.size.width - rowWidth) / 2;

        UIView *host = [identifiers[index] isEqualToString:@"local"]
            ? self.localTileHost
            : self.tileHosts[identifiers[index]];
        if (!host) { continue; }
        host.frame = CGRectMake(originX + column * (tileWidth + kTileGap),
                                originY + row * (tileHeight + kTileGap),
                                tileWidth,
                                tileHeight);
    }
}

#pragma mark - Preview and join

/// Opens the camera/microphone and parks the room at "prepared": capture runs, nothing is
/// published. Permissions are requested here, before the SDK reaches capture, so the system
/// prompts belong to the preview step the user asked for.
- (void)beginPreview {
    JitsiSDK *sdk = [JitsiSDK shared];
    NSString *room = [self trimmed:self.roomField.text];
    NSString *name = [self trimmed:self.displayNameField.text];
    if (!sdk.isConnected || room.length == 0 || name.length == 0) {
        self.joinAfterPreview = NO;
        return;
    }
    if (self.previewPreparing) {
        return;
    }
    if (sdk.isPreviewing
        && [room isEqualToString:self.preparedRoom]
        && [name isEqualToString:self.preparedName]) {
        return;
    }
    self.previewPreparing = YES;
    if (sdk.isPreviewing) {
        [sdk stopPreview];
        [self detachLocalCanvas];
    }
    self.isPreviewPrepared = NO;
    self.preparedRoom = nil;
    self.preparedName = nil;
    self.statusLabel.text = @"Requesting camera and microphone…";
    [self refreshUI];

    __weak typeof(self) weakSelf = self;
    [self requestCapturePermissions:^(BOOL cameraGranted, BOOL microphoneGranted) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        if (!cameraGranted) { self.wantVideoOn = NO; }
        if (!microphoneGranted) { self.wantAudioOn = NO; }
        [self appendLog:[NSString stringWithFormat:@"permissions camera=%@ microphone=%@",
                         cameraGranted ? @"granted" : @"denied",
                         microphoneGranted ? @"granted" : @"denied"]];
        if (!cameraGranted || !microphoneGranted) {
            [self showCapturePermissionAlertCamera:cameraGranted microphone:microphoneGranted];
        }
        if (!cameraGranted && !microphoneGranted) {
            self.previewPreparing = NO;
            self.statusLabel.text = @"Camera and microphone are blocked. Enable them in Settings, then tap Preview & join.";
            self.joinAfterPreview = NO;
            [self refreshUI];
            return;
        }

        [sdk preparePreview:room
                displayName:name
                      email:nil
                  avatarURL:nil
                      audio:self.wantAudioOn
                      video:self.wantVideoOn
                 completion:^(NSError *error) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) { return; }
            self.previewPreparing = NO;
            if (error) {
                [self reportFailure:@"preparePreview" error:error];
                self.isPreviewPrepared = NO;
                self.joinAfterPreview = NO;
                [self refreshUI];
                return;
            }
            self.isPreviewPrepared = YES;
            self.preparedRoom = room;
            self.preparedName = name;
            self.statusLabel.text = @"Preview ready — check your microphone and camera, then tap Join now.";
            [self appendLog:@"Preview ready; the room is not published yet."];
            [self refreshUI];
            if (self.autoJoinRequested && !self.didAutoJoin) {
                self.didAutoJoin = YES;
                [self joinTapped:nil];
            } else if (self.joinAfterPreview) {
                self.joinAfterPreview = NO;
                [self joinTapped:nil];
            }
        }];
    }];
}

- (void)requestCapturePermissions:(void (^)(BOOL cameraGranted, BOOL microphoneGranted))completion {
    dispatch_group_t group = dispatch_group_create();
    __block BOOL cameraGranted = NO;
    __block BOOL microphoneGranted = NO;

    dispatch_group_enter(group);
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo
                             completionHandler:^(BOOL granted) {
        cameraGranted = granted;
        dispatch_group_leave(group);
    }];
    dispatch_group_enter(group);
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio
                             completionHandler:^(BOOL granted) {
        microphoneGranted = granted;
        dispatch_group_leave(group);
    }];
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        completion(cameraGranted, microphoneGranted);
    });
}

- (void)showCapturePermissionAlertCamera:(BOOL)cameraGranted microphone:(BOOL)microphoneGranted {
    NSMutableArray<NSString *> *blocked = [NSMutableArray array];
    if (!cameraGranted) { [blocked addObject:@"Camera"]; }
    if (!microphoneGranted) { [blocked addObject:@"Microphone"]; }
    if (blocked.count == 0) { return; }

    NSString *message = [NSString stringWithFormat:
        @"%@ access is denied. The preview continues with what is allowed; enable %@ in Settings to use %@.",
        [blocked componentsJoinedByString:@" and "],
        blocked.count > 1 ? @"them" : @"it",
        blocked.count > 1 ? @"them" : @"it"];
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"Permission needed"
                                            message:message
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Open Settings"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        NSURL *url = [NSURL URLWithString:UIApplicationOpenSettingsURLString];
        if (url) {
            [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
        }
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Not now"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Actions

- (void)connectTapped:(id)sender {
    [self.view endEditing:YES];

    NSString *serviceURL = [self normalizedServiceURL:[self trimmed:self.serviceURLField.text]];
    NSString *domain = [self trimmed:self.domainField.text];
    NSString *muc = [self trimmed:self.mucField.text];
    NSString *token = [self trimmed:self.tokenField.text];

    if (serviceURL.length == 0 || domain.length == 0 || muc.length == 0) {
        [self alert:@"Service URL, XMPP domain and MUC are required."];
        return;
    }
    
    
    [[NSFileManager defaultManager] removeItemAtPath:[self fileDirectory] error:nil];

    self.connectButton.enabled = NO;
    self.statusLabel.text = @"Bootstrapping…";

    // The engine reads this only while installing; a second Connect reuses the installed
    // engine, so a toggle change needs an app relaunch.
    JitsiSDK *sdk = [JitsiSDK shared];
    
    
    sdk.videoFollowsDeviceRotation = NO;
    sdk.defaultCanvasStyle.showsAudioLevel = NO;
    sdk.useCustomAudioDevice = YES;
//    sdk.useCustomAudioDevice = self.customADMSwitch.isOn;
    // Also read at bootstrap: a change needs a relaunch.
    sdk.mergesRemoteScreenShareWithCamera = YES;
    sdk.preferredAudioOutput = JitsiAudioOutputRouteReceiver;
    // `JITSI_DEMO_RECORD_DIR` points recordings at a custom folder (Documents keeps them out
    // of Caches, which iOS may purge). Names are `<meetingID>-<kind>-<timestamp>.mov`
    // (`.mp4` when `recordingFragmentInterval` is 0).
//    NSString *recordDir = NSProcessInfo.processInfo.environment[@"JITSI_DEMO_RECORD_DIR"];
    NSString *recordDir = [self fileDirectory];
    NSLog(@"[recordDir] %@",recordDir);
    if (recordDir.length > 0) {
        sdk.recordingDirectory = [NSURL fileURLWithPath:recordDir isDirectory:YES];
    }
    // `.part` files a non-fragmented recording left behind: the recovery path after a
    // force-quit. Fragmented recordings keep their final `.mov` name and stay playable.
    for (NSURL *url in sdk.recoverableRecordingFiles) {
        [self appendLog:[NSString stringWithFormat:@"recoverable recording: %@", url.path]];
    }
    // Free-space policy override, so the automatic stop can be driven on a device whose disk is
    // nowhere near full: set the low-water mark above the free space and recording stops itself.
    NSString *minFreeMB = NSProcessInfo.processInfo.environment[@"JITSI_DEMO_MIN_FREE_MB"];
    NSString *lowWaterMB = NSProcessInfo.processInfo.environment[@"JITSI_DEMO_LOW_WATER_MB"];
    if (minFreeMB.length > 0 || lowWaterMB.length > 0) {
        JitsiRecordingStorageLimits *limits = [JitsiRecordingStorageLimits standard];
        limits.startHeadroomSeconds = 0;
        limits.lowWaterHeadroomSeconds = 0;
        if (minFreeMB.length > 0) {
            limits.minimumStartBytes = 100 * 1024 * 1024 * 1024;
        }
        if (lowWaterMB.length > 0) {
            limits.minimumLowWaterBytes = lowWaterMB.longLongValue * 1024 * 1024;
        }
        sdk.recordingStorageLimits = limits;
        [self appendLog:[NSString stringWithFormat:@"recording limits: start>=%lldMB low<%lldMB",
                         limits.minimumStartBytes / (1024 * 1024),
                         limits.minimumLowWaterBytes / (1024 * 1024)]];
    }
    // Video preset: `JITSI_DEMO_RECORD_QUALITY=fidelity|balanced|efficiency` (default
    // balanced = H.264 High 3.5 Mbps @15 fps). `efficiency` asks for HEVC; on a device without
    // it the recorder logs a fallback and writes H.264 instead.
    NSString *quality = [NSProcessInfo.processInfo.environment[@"JITSI_DEMO_RECORD_QUALITY"]
                         lowercaseString];
    quality = @"fidelity";
    if (quality.length > 0) {
        if ([quality isEqualToString:@"fidelity"]) {
            sdk.recordingQuality = JitsiRecordingQualityFidelity;
        } else if ([quality isEqualToString:@"efficiency"]) {
            sdk.recordingQuality = JitsiRecordingQualityEfficiency;
        } else if (![quality isEqualToString:@"balanced"]) {
            [self appendLog:[NSString stringWithFormat:@"ignoring unknown recording quality: %@", quality]];
        }
    }
    [self appendLog:[NSString stringWithFormat:@"recording quality=%d (0 fidelity, 1 balanced, 2 efficiency)",
                     (int)sdk.recordingQuality]];
    [self appendLog:[NSString stringWithFormat:@"bootstrap conferenceHost=%@ customADM=%d",
                     [self hostFromServiceURL:serviceURL], sdk.useCustomAudioDevice]];

    __weak typeof(self) weakSelf = self;
    
    [sdk bootstrapWithConferenceHost:[self hostFromServiceURL:serviceURL]
                                          logLevel:JitsiLogLevelInfo
                                    debugSignaling:NO
                                            region:@"chinaMainland"
                                        completion:^(NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        if (error) {
            [self reportFailure:@"bootstrap" error:error];
            return;
        }
        self.bootstrapped = YES;
        self.statusLabel.text = @"Connecting…";
        NSString *transport = [self selectedTransport];
        [self appendLog:[NSString stringWithFormat:@"connect serviceUrl=%@ domain=%@ muc=%@ transport=%@",
                         serviceURL, domain, muc, transport]];

        [[JitsiSDK shared] connectWithServiceURL:serviceURL
                                          domain:domain
                                             muc:muc
                                           token:token.length > 0 ? token : nil
                                        username:nil
                                        password:nil
                                       transport:transport
                                      completion:^(NSError *connectError) {
            __strong typeof(weakSelf) innerSelf = weakSelf;
            if (!innerSelf) { return; }
            if (connectError) {
                [innerSelf reportFailure:@"connect" error:connectError];
                return;
            }
            [innerSelf appendLog:@"CONNECTED — cross-signaling is up"];
            [innerSelf refreshUI];
            if (innerSelf.autoJoinSwitch.isOn) {
                [innerSelf appendLog:@"Auto-join is on; the preview opens first, then the room."];
                innerSelf.joinAfterPreview = YES;
            }
            [innerSelf beginPreview];
        }];
    }];
}

- (void)joinTapped:(id)sender {
    [self.view endEditing:YES];

    JitsiSDK *sdk = [JitsiSDK shared];
    if (!sdk.isConnected) {
        [self alert:@"Connect to the server first."];
        return;
    }
    NSString *room = [self trimmed:self.roomField.text];
    NSString *name = [self trimmed:self.displayNameField.text];
    if (room.length == 0 || name.length == 0) {
        [self alert:@"Room and display name are required."];
        return;
    }
    [self rememberRoom];
    if (self.previewPreparing) {
        self.joinAfterPreview = YES;
        [self appendLog:@"Join queued until the preview is ready."];
        return;
    }
    // Preview first, publish second: the camera is already open, so joining reuses the
    // capture instead of flashing it off and on again.
    if (!sdk.isPreviewing
        || !self.isPreviewPrepared
        || ![room isEqualToString:self.preparedRoom]
        || ![name isEqualToString:self.preparedName]) {
        self.joinAfterPreview = YES;
        [self beginPreview];
        return;
    }

    NSString *password = [self trimmed:self.passwordField.text];
    self.prejoinJoinButton.enabled = NO;
    self.statusLabel.text = @"Joining…";
    [self appendLog:[NSString stringWithFormat:@"joinPrepared room=%@ name=%@ mic=%@ camera=%@",
                     room, name,
                     sdk.isAudioMuted ? @"muted" : @"live",
                     sdk.isVideoMuted ? @"muted" : @"live"]];

    __weak typeof(self) weakSelf = self;
    [sdk joinPreparedRoomWithPassword:(password.length > 0 ? password : nil)
                           completion:^(NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        if (error) {
            [self reportFailure:@"joinPreparedRoom" error:error];
            if ([JitsiSDK shared].requiresPassword) {
                [self appendLog:@"This room needs a password; fill it in and tap Join now again."];
            }
            [self refreshUI];
            return;
        }
        [self appendLog:@"JOINED — room is live"];
        [self refreshUI];
    }];
}

- (void)prejoinBackTapped:(id)sender {
    // Releasing capture keeps the XMPP connection; tapping Preview & join later reopens it
    // first, so nothing is published unseen.
    [[JitsiSDK shared] stopPreview];
    [self detachLocalCanvas];
    self.previewPreparing = NO;
    self.isPreviewPrepared = NO;
    self.preparedRoom = nil;
    self.preparedName = nil;
    self.joinAfterPreview = NO;
    [self appendLog:@"Preview closed — the connection stays open."];
    self.statusLabel.text = @"Connected. Tap Preview & join when ready.";
    [self refreshUI];
}

- (void)toggleAudioTapped:(id)sender {
    JitsiSDK *sdk = [JitsiSDK shared];
    if (!sdk.isPreviewing && !sdk.isJoined) {
        self.wantAudioOn = !self.wantAudioOn;
        [self appendLog:self.wantAudioOn
            ? @"Microphone will be live on join."
            : @"Microphone will enter muted; the track is still created."];
        [self updatePrejoinControls];
        return;
    }
    __weak typeof(self) weakSelf = self;
    [sdk setAudioMuted:!sdk.isAudioMuted completion:^(NSError *error) {
        if (error) {
            [weakSelf reportFailure:@"setAudioMuted" error:error];
            return;
        }
        [weakSelf appendLog:[JitsiSDK shared].isAudioMuted ? @"Microphone muted" : @"Microphone live"];
        [weakSelf refreshUI];
    }];
}

- (void)toggleVideoTapped:(id)sender {
    JitsiSDK *sdk = [JitsiSDK shared];
    if (!sdk.isPreviewing && !sdk.isJoined) {
        self.wantVideoOn = !self.wantVideoOn;
        [self appendLog:self.wantVideoOn
            ? @"Camera will be live on join."
            : @"Camera will enter muted; the track is still created."];
        [self updatePrejoinControls];
        return;
    }
    __weak typeof(self) weakSelf = self;
    [sdk setVideoMuted:!sdk.isVideoMuted completion:^(NSError *error) {
        if (error) {
            [weakSelf reportFailure:@"setVideoMuted" error:error];
            return;
        }
        [weakSelf appendLog:[JitsiSDK shared].isVideoMuted ? @"Camera muted" : @"Camera live"];
        [weakSelf refreshUI];
    }];
}

- (void)switchCameraTapped:(id)sender {
    __weak typeof(self) weakSelf = self;
    [[JitsiSDK shared] switchCameraWithCompletion:^(NSError *error) {
        if (error) {
            [weakSelf reportFailure:@"switchCamera" error:error];
        } else {
            [weakSelf appendLog:@"Camera flipped"];
        }
    }];
}

#pragma mark - Virtual background

- (void)backgroundTapped:(id)sender {
    
    
    [self printAllFilesInfoInDirectory:[self fileDirectory]];
    
    
//    JitsiSDK *sdk = [JitsiSDK shared];
//    NSString *current = sdk.virtualBackgroundMode;
//    UIAlertController *sheet = [UIAlertController
//        alertControllerWithTitle:@"Virtual background"
//                         message:[NSString stringWithFormat:@"Current: %@", current]
//                  preferredStyle:UIAlertControllerStyleActionSheet];
//    __weak typeof(self) weakSelf = self;
//    [sheet addAction:[UIAlertAction actionWithTitle:@"None"
//                                             style:UIAlertActionStyleDefault
//                                           handler:^(UIAlertAction *action) {
//        [weakSelf applyVirtualBackgroundMode:@"none"];
//    }]];
//    [sheet addAction:[UIAlertAction actionWithTitle:@"Blur"
//                                             style:UIAlertActionStyleDefault
//                                           handler:^(UIAlertAction *action) {
//        [weakSelf applyVirtualBackgroundMode:@"blur"];
//    }]];
//    [sheet addAction:[UIAlertAction actionWithTitle:@"Choose image…"
//                                             style:UIAlertActionStyleDefault
//                                           handler:^(UIAlertAction *action) {
//        [weakSelf pickBackgroundImage];
//    }]];
//    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
//    // iPad and the phone in landscape need an anchor; without it UIKit throws.
//    UIPopoverPresentationController *popover = sheet.popoverPresentationController;
//    if (popover && [sender isKindOfClass:[UIView class]]) {
//        popover.sourceView = sender;
//        popover.sourceRect = [sender bounds];
//    }
//    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)observeDirectoryChange {
    NSString *filePath = [self fileDirectory];
    NSURL *url = [NSURL fileURLWithPath:filePath isDirectory:YES];
    NSFileManager *fdm = [NSFileManager defaultManager];
    int fd = open(url.fileSystemRepresentation, O_EVTONLY);
    if (fd < 0) return;
    dispatch_queue_t queue = dispatch_queue_create("screenshare.state", DISPATCH_QUEUE_SERIAL);
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, fd,
        DISPATCH_VNODE_WRITE | DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_ATTRIB | DISPATCH_VNODE_LINK, queue);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(src, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        unsigned long eventType = dispatch_source_get_data(src);
        if (eventType & DISPATCH_VNODE_DELETE || eventType & DISPATCH_VNODE_RENAME) {
            dispatch_source_cancel(src);
        } else if (eventType & DISPATCH_VNODE_WRITE) {
            NSLog(@"✅ 目录内容发生变化（写入/新增/删除文件）");
            [strongSelf printAllFilesInfoInDirectory:filePath];
        }
    });
    dispatch_source_set_cancel_handler(src, ^{ close(fd); });
    dispatch_resume(src);
}

- (void)printAllFilesInfoInDirectory:(NSString *)directoryPath {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    
    // 检查路径是否存在
    BOOL isDirectory = NO;
    BOOL exists = [fileManager fileExistsAtPath:directoryPath isDirectory:&isDirectory];
    if (!exists || !isDirectory) {
        NSLog(@"❌ 路径不存在或不是一个目录: %@", directoryPath);
        return;
    }
    
    // 递归获取目录下所有文件和子目录的绝对路径
    NSArray<NSString *> *subPaths = [fileManager subpathsOfDirectoryAtPath:directoryPath error:nil];
    
    if (subPaths.count == 0) {
        NSLog(@"📂 目录为空: %@", directoryPath);
        return;
    }
    
    NSLog(@"\n========== 📂 开始扫描目录: %@ ==========", directoryPath.lastPathComponent);
    
    for (NSString *relativePath in subPaths) {
        // 拼接出完整的绝对路径
        NSString *fullPath = [directoryPath stringByAppendingPathComponent:relativePath];
        
        // 获取文件属性
        NSError *error = nil;
        NSDictionary *attributes = [fileManager attributesOfItemAtPath:fullPath error:&error];
        
        if (error) {
            NSLog(@"⚠️ 无法读取属性 [%@]: %@", relativePath, error.localizedDescription);
            continue;
        }
        
        // 提取关键信息
        BOOL isDir = [attributes[NSFileType] isEqualToString:NSFileTypeDirectory];
        unsigned long long fileSize = [attributes[NSFileSize] unsignedLongLongValue];
        NSDate *modifiedDate = attributes[NSFileModificationDate];
        
        // 格式化时间
        NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";
        NSString *dateStr = [formatter stringFromDate:modifiedDate];
        
        // 格式化文件大小
        NSString *sizeStr = isDir ? @"<DIR>" : [self stringFromBytes:fileSize];
        
        // 打印信息
        NSLog(@"[RECORD]%@ | 大小: %10@ | 修改时间: %@ | 路径: %@",
              isDir ? @"📁" : @"📄",
              sizeStr,
              dateStr,
              relativePath);
    }
    NSLog(@"========== ✅ 扫描结束，共 %lu 项 ==========\n", (unsigned long)subPaths.count);
}

/// 辅助方法：将字节数格式化为易读的字符串
- (NSString *)stringFromBytes:(unsigned long long)bytes {
    if (bytes < 1024) {
        return [NSString stringWithFormat:@"%llu B", bytes];
    } else if (bytes < 1024 * 1024) {
        return [NSString stringWithFormat:@"%.2f KB", bytes / 1024.0];
    } else if (bytes < 1024 * 1024 * 1024) {
        return [NSString stringWithFormat:@"%.2f MB", bytes / (1024.0 * 1024.0)];
    } else {
        return [NSString stringWithFormat:@"%.2f GB", bytes / (1024.0 * 1024.0 * 1024.0)];
    }
}

- (NSString *)fileDirectory {
    NSString *documentPath = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES)[0];;
    return [documentPath stringByAppendingPathComponent:@"record"];
}

/// `none` / `blur`; the image path goes through the picker instead.
- (void)applyVirtualBackgroundMode:(NSString *)mode {
    JitsiSDK *sdk = [JitsiSDK shared];
    __weak typeof(self) weakSelf = self;
    if ([mode isEqualToString:@"blur"]) {
        [sdk setVirtualBackgroundBlurEnabled:YES completion:^(NSError *error) {
            if (error) {
                [weakSelf reportFailure:@"setVirtualBackgroundBlur" error:error];
                return;
            }
            [weakSelf appendLog:[NSString stringWithFormat:@"virtual background → %@",
                                 [JitsiSDK shared].virtualBackgroundMode]];
            [weakSelf refreshBackgroundButton];
        }];
        return;
    }
    [sdk clearVirtualBackgroundWithCompletion:^(NSError *error) {
        if (error) {
            [weakSelf reportFailure:@"clearVirtualBackground" error:error];
            return;
        }
        [weakSelf appendLog:[NSString stringWithFormat:@"virtual background → %@",
                             [JitsiSDK shared].virtualBackgroundMode]];
        [weakSelf refreshBackgroundButton];
    }];
}

- (void)pickBackgroundImage {
    PHPickerConfiguration *configuration = [[PHPickerConfiguration alloc] init];
    configuration.filter = [PHPickerFilter imagesFilter];
    configuration.selectionLimit = 1;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:configuration];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (results.count == 0) {
        [self appendLog:@"background image picker cancelled"];
        return;
    }
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (![provider canLoadObjectOfClass:[UIImage class]]) {
        [self appendLog:@"background image: provider cannot load a UIImage"];
        return;
    }
    __weak typeof(self) weakSelf = self;
    [provider loadObjectOfClass:[UIImage class]
              completionHandler:^(id<NSItemProviderReading> object, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![object isKindOfClass:[UIImage class]]) {
                [weakSelf appendLog:[NSString stringWithFormat:@"background image load failed: %@",
                                     error.localizedDescription ?: @"unknown"]];
                return;
            }
            // The SDK bakes the orientation in and caps the long edge; a photo-library shot
            // therefore reaches the compositor upright and at frame scale.
            [[JitsiSDK shared] setVirtualBackgroundImage:(UIImage *)object
                                             completion:^(NSError *completionError) {
                if (completionError) {
                    [weakSelf reportFailure:@"setVirtualBackgroundImage" error:completionError];
                    return;
                }
                [weakSelf appendLog:[NSString stringWithFormat:@"virtual background → %@ (%@)",
                                     [JitsiSDK shared].virtualBackgroundMode,
                                     NSStringFromCGSize(((UIImage *)object).size)]];
                [weakSelf refreshBackgroundButton];
            }];
        });
    }];
}

- (void)refreshBackgroundButton {
    BOOL on = ![[JitsiSDK shared].virtualBackgroundMode isEqualToString:@"none"];
    self.backgroundButton.tintColor = on ? [UIColor systemGreenColor] : [UIColor whiteColor];
    self.backgroundButton.accessibilityValue = [JitsiSDK shared].virtualBackgroundMode;
}

- (void)toggleAudioRouteTapped:(id)sender {
    JitsiSDK *sdk = [JitsiSDK shared];
    JitsiAudioOutputRoute next = sdk.audioOutputRoute == JitsiAudioOutputRouteSpeaker
        ? JitsiAudioOutputRouteReceiver : JitsiAudioOutputRouteSpeaker;
    [self requestAudioRoute:next];
}

- (void)requestAudioRoute:(JitsiAudioOutputRoute)route {
    JitsiSDK *sdk = [JitsiSDK shared];
    __weak typeof(self) weakSelf = self;
    [sdk setAudioOutputRoute:route completion:^(NSError *error) {
        if (error) {
            [weakSelf reportFailure:@"setAudioOutputRoute" error:error];
            return;
        }
        [sdk audioOutputRouteWithCompletion:^(JitsiAudioOutputRoute current, NSError *routeError) {
            if (routeError) {
                [weakSelf reportFailure:@"audioOutputRoute" error:routeError];
            } else {
                [weakSelf appendLog:[NSString stringWithFormat:@"Requested %@ → audio on %@",
                                     [JitsiAudioOutputRoutes nameForRoute:route], [JitsiAudioOutputRoutes nameForRoute:current]]];
            }
            [weakSelf refreshUI];
        }];
    }];
}

- (void)toggleRecordingTapped:(id)sender {
    JitsiSDK *sdk = [JitsiSDK shared];
    if (self.recordingTransitioning) { return; }
    self.recordingTransitioning = YES;
    [self refreshUI];

    __weak typeof(self) weakSelf = self;
    if (sdk.isLocalRecording) {
        [self appendLog:@"recording stop requested"];
        [sdk stopLocalRecordingWithCompletion:^(NSURL *url, NSError *error) {
            weakSelf.recordingTransitioning = NO;
            if (error) {
                [weakSelf reportFailure:@"stopLocalRecording" error:error];
            } else {
                [weakSelf appendLog:[NSString stringWithFormat:@"recording saved: %@", url.path]];
                [weakSelf saveRecordingToPhotos:url];
            }
            [weakSelf refreshUI];
        }];
    } else {
        [self appendLog:@"recording start requested"];
        [sdk startLocalRecordingWithCompletion:^(NSURL *url, NSError *error) {
            weakSelf.recordingTransitioning = NO;
            if (error) {
                [weakSelf reportFailure:@"startLocalRecording" error:error];
            } else {
                [weakSelf appendLog:[NSString stringWithFormat:@"recording started: %@", url.lastPathComponent]];
            }
            [weakSelf refreshUI];
        }];
    }
}

/// Records what the app shows (ReplayKit). Audio still comes from the injected audio device,
/// so this needs `JITSI_DEMO_CUSTOM_ADM=1` to end up with a sound track.
- (void)toggleScreenRecordingTapped:(id)sender {
    JitsiSDK *sdk = [JitsiSDK shared];
    if (self.recordingTransitioning) { return; }
    self.recordingTransitioning = YES;
    [self refreshUI];

    __weak typeof(self) weakSelf = self;
    if (sdk.isScreenRecording) {
        [self appendLog:@"screen recording stop requested"];
        [sdk stopScreenRecordingWithCompletion:^(NSURL *url, NSError *error) {
            weakSelf.recordingTransitioning = NO;
            if (error) {
                [weakSelf reportFailure:@"stopScreenRecording" error:error];
            } else {
                [weakSelf appendLog:[NSString stringWithFormat:@"screen recording saved: %@", url.path]];
                [weakSelf saveRecordingToPhotos:url];
            }
            [weakSelf refreshUI];
        }];
    } else {
        [self appendLog:@"screen recording start requested"];
        NSString *dir = [self fileDirectory];
        NSString *fileName = [self.roomField.text stringByAppendingFormat:@"%ld.mov",++_index];
        NSString *filePath = [dir stringByAppendingPathComponent:fileName];
    
        
        
        
        [sdk startScreenRecordingWithAppendingTo:[NSURL fileURLWithPath:filePath] completion:^(NSURL * _Nullable url, NSError * _Nullable error) {
            weakSelf.recordingTransitioning = NO;
            if (error) {
                [weakSelf reportFailure:@"startScreenRecording" error:error];
            } else {
                [weakSelf appendLog:[NSString stringWithFormat:@"screen recording started: %@", url.lastPathComponent]];
            }
            [weakSelf refreshUI];
        }];
//        [sdk startScreenRecordingWithCompletion:^(NSURL *url, NSError *error) {
//            
//        }];
    }
}

/// Records for `autoScreenSeconds` counted from the moment ReplayKit actually starts: the
/// start completion can take seconds, and counting from the tap would shorten the file.
- (void)startAutoScreenRecording {
    JitsiSDK *sdk = [JitsiSDK shared];
    if (self.recordingTransitioning || sdk.isScreenRecording) { return; }
    self.recordingTransitioning = YES;
    [self refreshUI];
    [self appendLog:@"auto screen recording start requested"];

    __weak typeof(self) weakSelf = self;
    [sdk startScreenRecordingWithCompletion:^(NSURL *url, NSError *error) {
        weakSelf.recordingTransitioning = NO;
        if (error) {
            [weakSelf reportFailure:@"startScreenRecording" error:error];
            [weakSelf refreshUI];
            return;
        }
        [weakSelf appendLog:[NSString stringWithFormat:@"auto screen recording started: %@", url.lastPathComponent]];
        [weakSelf refreshUI];
        dispatch_after(
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(weakSelf.autoScreenSeconds * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
                [weakSelf toggleScreenRecordingTapped:nil];
            });
    }];
}

#pragma mark - Screen share

/// `startScreenShareWithCompletion:` creates the desktop track and attaches it to the room;
/// the broadcast picker then lets the user feed it ReplayKit frames. Stopping only detaches
/// the track — the system broadcast must be stopped from its own control, iOS has no API.
- (void)shareScreenTapped:(id)sender {
    JitsiSDK *sdk = [JitsiSDK shared];
    if (!sdk.isJoined) {
        [self alert:@"Join a room before sharing your screen."];
        return;
    }
    if (self.screenShareTransitioning) { return; }

    if (sdk.isScreenSharing) {
        [sdk stopScreenShare];
        [self appendLog:@"screen share stop requested"];
        [self dismissBroadcastPicker];
        [self refreshUI];
        return;
    }

    // On iOS 27+ the SDK captures with ScreenCaptureKit and presents the system
    // content-sharing picker from `startScreenShareWithCompletion:`; there is no extension,
    // no App Group socket, and nothing for this class to present.
    BOOL systemPicker = sdk.usesSystemScreenSharePicker;

    // lib-jitsi-meet reports every getDisplayMedia failure as "User canceled screen sharing
    // prompt", so check the native prerequisites here and name the real problem.
    if (!systemPicker) {
        NSString *problem = [self screenShareSetupProblem];
        if (problem.length > 0) {
            [self appendLog:[NSString stringWithFormat:@"startScreenShare blocked — %@", problem]];
            [self alert:problem];
            return;
        }
    }

    self.screenShareTransitioning = YES;
    [self refreshUI];
    __weak typeof(self) weakSelf = self;
    [self appendLog:systemPicker ? @"startScreenShare requested (system picker)"
                                 : @"startScreenShare requested"];
    [sdk startScreenShareWithCompletion:^(NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        self.screenShareTransitioning = NO;
        if (error) {
            [self appendLog:@"lib maps any getDisplayMedia rejection to this error; the "
                             @"underlying native reason is in the Xcode console."];
            [self reportFailure:@"startScreenShare" error:error];
            [self refreshUI];
            return;
        }
        [self appendLog:systemPicker
            ? @"startScreenShare ok — confirm the system picker; frames follow immediately"
            : @"startScreenShare ok — desktop track live, waiting for broadcast frames"];
        [self refreshUI];
        if (!systemPicker) {
            [self presentBroadcastPicker];
        }
    }];
}

/// Mirrors `ScreenShareReceiver.start`: the App Group container, the `sockaddr_un` path limit
/// (104 bytes, simulator containers are far past it) and the embedded extension. Returns nil
/// when the share can proceed.
- (nullable NSString *)screenShareSetupProblem {
    NSFileManager *files = [NSFileManager defaultManager];
    NSURL *container = [files containerURLForSecurityApplicationGroupIdentifier:kScreenShareAppGroup];
    if (!container) {
        return [NSString stringWithFormat:
            @"App Group %@ is unavailable in this build. Sign the app with a provisioning "
            @"profile that includes it (builds made with CODE_SIGNING_ALLOWED=NO carry no "
            @"entitlements), then relaunch.", kScreenShareAppGroup];
    }

    NSString *socketPath = [[container URLByAppendingPathComponent:kScreenShareSocketFile] path];
    NSUInteger pathBytes = [socketPath lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (pathBytes >= kMaxScreenShareSocketPath) {
        return [NSString stringWithFormat:
            @"The App Group socket path is %lu bytes and the kernel limit is %lu "
            @"(sockaddr_un.sun_path). Simulator containers are always too long — run the "
            @"screen-share test on a device.\n%@",
            (unsigned long)pathBytes, (unsigned long)(kMaxScreenShareSocketPath - 1), socketPath];
    }

    NSURL *appex = [[[NSBundle mainBundle] builtInPlugInsURL]
        URLByAppendingPathComponent:@"JitsiBroadcastExtension.appex"];
    if (!appex || ![files fileExistsAtPath:appex.path]) {
        return @"JitsiBroadcastExtension.appex is not embedded in this build; run "
               @"`xcodegen generate` + `pod install` and rebuild.";
    }

    [self appendLog:[NSString stringWithFormat:@"screen share preflight ok: %@", socketPath]];
    return nil;
}

- (void)presentBroadcastPicker {
    if (self.broadcastPickerController.presentingViewController) { return; }
    if (self.presentedViewController) {
        // Another sheet owns the presentation; starting the broadcast from Control Center
        // still reaches the App Group socket, so this is a hint rather than a failure.
        [self appendLog:@"broadcast picker skipped: close the open sheet, then tap Share again"];
        return;
    }
    LJMeetBroadcastPickerController *picker = [[LJMeetBroadcastPickerController alloc] init];
    picker.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *presentation = picker.sheetPresentationController;
        presentation.detents = @[UISheetPresentationControllerDetent.mediumDetent];
        presentation.prefersGrabberVisible = YES;
    }
    self.broadcastPickerController = picker;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)dismissBroadcastPicker {
    LJMeetBroadcastPickerController *picker = self.broadcastPickerController;
    self.broadcastPickerController = nil;
    if (picker.presentingViewController) {
        [picker dismissViewControllerAnimated:YES completion:nil];
    }
}

/// Copies a finished MP4 into Photos so a device run leaves an artifact outside the app
/// container (the file itself stays in `Library/Caches/`).
- (void)saveRecordingToPhotos:(NSURL *)url {
    __weak typeof(self) weakSelf = self;
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:url];
    } completionHandler:^(BOOL success, NSError * _Nullable error) {
        [weakSelf appendLog:[NSString stringWithFormat:@"save recording File %@", success ? @"YES" : @"NO"]];
    }];
}

- (void)leaveTapped:(id)sender {
    [self appendLog:@"leave"];
    [[JitsiSDK shared] leave];
    [self resetAfterCall];
    [self refreshUI];
}

- (void)disconnectTapped:(id)sender {
    [self appendLog:@"disconnect"];
    [[JitsiSDK shared] disconnect];
    [self resetAfterCall];
    [self refreshUI];
}

- (void)resetAfterCall {
    [self resetTiles];
    [self stopMeetingTimer];
    self.recordingTransitioning = NO;
    self.screenShareTransitioning = NO;
    self.didStartAutoRecord = NO;
    self.didStartAutoScreen = NO;
    self.didStartAutoScreenShare = NO;
    [self dismissBroadcastPicker];
    self.previewPreparing = NO;
    self.isPreviewPrepared = NO;
    self.preparedRoom = nil;
    self.preparedName = nil;
    self.joinAfterPreview = NO;
}

#pragma mark - Sheets

- (void)peopleTapped:(id)sender {
    PeopleSheetViewController *sheet = [[PeopleSheetViewController alloc] init];
    [sheet reloadWithSDK:[JitsiSDK shared] localName:[self localName]];
    sheet.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *presentation = sheet.sheetPresentationController;
        presentation.detents = @[UISheetPresentationControllerDetent.mediumDetent,
                                 UISheetPresentationControllerDetent.largeDetent];
        presentation.prefersGrabberVisible = YES;
    }
    self.peopleSheet = sheet;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)logsTapped:(id)sender {
    LogSheetViewController *sheet = [[LogSheetViewController alloc] init];
    [sheet setLogText:self.logView.text];
    sheet.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *presentation = sheet.sheetPresentationController;
        presentation.detents = @[UISheetPresentationControllerDetent.mediumDetent,
                                 UISheetPresentationControllerDetent.largeDetent];
        presentation.prefersGrabberVisible = YES;
    }
    self.logSheet = sheet;
    [self presentViewController:sheet animated:YES completion:nil];
}

#pragma mark - JitsiSDKDelegate

- (void)jitsiDidChangeState:(NSDictionary<NSString *,id> *)state {
    JitsiSDK *sdk = [JitsiSDK shared];

    if (!sdk.isConnected) {
        // Leave/disconnect already tear the view down; this also covers a remote shutdown.
        [self resetAfterCall];
    }

    [self refreshUI];

    if (sdk.isJoined) {
        if (self.autoRecordSeconds > 0 && !self.didStartAutoRecord) {
            self.didStartAutoRecord = YES;
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSelf toggleRecordingTapped:nil];
                dispatch_after(
                    dispatch_time(DISPATCH_TIME_NOW, (int64_t)(weakSelf.autoRecordSeconds * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                        [weakSelf toggleRecordingTapped:nil];
                    });
            });
        }
        if (self.autoScreenSeconds > 0 && !self.didStartAutoScreen) {
            self.didStartAutoScreen = YES;
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSelf startAutoScreenRecording];
            });
        }
        if (self.autoScreenShareRequested && !self.didStartAutoScreenShare) {
            self.didStartAutoScreenShare = YES;
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSelf shareScreenTapped:nil];
            });
        }
        if (self.audioRouteAfterJoin != JitsiAudioOutputRouteUnknown && !self.didApplyAudioRoute) {
            self.didApplyAudioRoute = YES;
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSelf requestAudioRoute:weakSelf.audioRouteAfterJoin];
            });
        }
        if (self.autoBackgroundBlur && !self.didApplyAutoBackground) {
            self.didApplyAutoBackground = YES;
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSelf applyVirtualBackgroundMode:@"blur"];
            });
        }
        if (self.unmuteAfterJoin && !self.didUnmuteAfterJoin) {
            self.didUnmuteAfterJoin = YES;
            // Proves the join-muted path created the tracks: both controls must be able to
            // switch them back on without re-entering the room.
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSelf toggleAudioTapped:nil];
                [weakSelf toggleVideoTapped:nil];
            });
        }
        if (self.sheetAfterJoin.length > 0 && !self.didOpenSheet) {
            self.didOpenSheet = YES;
            BOOL logs = [self.sheetAfterJoin isEqualToString:@"logs"];
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (logs) {
                    [weakSelf logsTapped:nil];
                } else {
                    [weakSelf peopleTapped:nil];
                }
            });
        }
        if (self.autoLeaveAfterJoin && !self.didAutoLeave) {
            self.didAutoLeave = YES;
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [weakSelf leaveTapped:nil]; });
        }
    } else if ([state[@"isWaitingInLobby"] boolValue]) {
        self.statusLabel.text = [state[@"isWaitingForHost"] boolValue]
            ? @"Waiting in the lobby for the host to start the meeting…"
            : @"Waiting in the lobby for a moderator to admit you…";
    } else if ([state[@"requiresPassword"] boolValue]) {
        self.statusLabel.text = @"This room requires a password.";
    } else if ([state[@"isMediaInterrupted"] boolValue]) {
        self.statusLabel.text = @"Media path interrupted; reconnecting…";
    } else if (sdk.isConnected) {
        // prepare/join emit state updates; do not overwrite the preview or join status.
        if (!self.previewPreparing && !sdk.isPreviewing && !sdk.isJoined) {
            self.statusLabel.text = @"Connected. Ready to preview and join.";
        }
    } else {
        self.statusLabel.text = @"Disconnected";
    }

    NSString *lastError = state[@"lastError"];
    if (lastError.length > 0) {
        [self appendLog:[NSString stringWithFormat:@"state.lastError=%@", lastError]];
    }
}

- (void)jitsiDidReceiveEvent:(NSString *)name payload:(NSDictionary<NSString *,id> *)payload {
    // Audio levels and stats arrive at camera/audio rate; keep the log readable. The route
    // has its own callback below, so the generic event line would just duplicate it.
    if ([name isEqualToString:@"audioLevels"] || [name containsString:@"Stats"]
        || [name isEqualToString:@"audioOutputRouteChanged"]) {
        return;
    }
    [self appendLog:[NSString stringWithFormat:@"event %@ %@", name, [self jsonString:payload]]];
}

- (void)jitsiDidChangeAudioOutputRoute:(JitsiAudioOutputRoute)route {
    [self appendLog:[NSString stringWithFormat:@"System audio route → %@", [JitsiAudioOutputRoutes nameForRoute:route]]];
    NSLog(@"[LJMeet] System audio route → %@", [JitsiAudioOutputRoutes nameForRoute:route]);
    [self refreshUI];
}

- (void)jitsiDidChangeScreenSharing:(BOOL)sharing {
    [self appendLog:sharing ? @"Screen share started" : @"Screen share stopped"];
    if (!sharing) {
        // The broadcast stopped (or the room disposed the track); the instructions sheet has
        // nothing left to offer.
        [self dismissBroadcastPicker];
    }
    [self refreshUI];
}

/// The finished file lives in `recordingDirectory` (caches by default) and is named
/// `<meetingID>-<recording|screen>-<yyyyMMdd-HHmmss>.mov`; the path is logged so it can be
/// pulled with Xcode (Devices → Download Container) or `devicectl device copy from`.
- (void)jitsiDidFinishLocalRecording:(NSURL *)fileURL error:(NSError *)error {
    // Both can be set: a disk-full stop closes the movie (file kept) and reports why.
    if (fileURL) {
        [self appendLog:[NSString stringWithFormat:@"recording file: %@", fileURL.path]];
    }
    if (error) {
        [self reportFailure:@"localRecording" error:error];
    }
    [self refreshUI];
}

- (void)jitsiDidJoinRemoteCanvas:(UIView *)canvasView
                   participantID:(NSString *)participantID
                     displayName:(NSString *)displayName {
    [self addRemoteTile:canvasView participantID:participantID];
    [self appendLog:[NSString stringWithFormat:@"canvas joined: %@",
                     displayName.length > 0 ? displayName : participantID]];
    
//    [[JitsiSDK shared] observeParticipantStats:participantID callback:^(NSDictionary<NSString *,id> * _Nullable stats, NSError * _Nullable error) {
//        NSLog(@"[stats] remote %@", stats);
//    }];
//    
//    [[JitsiSDK shared] observeLocalStats:^(NSDictionary<NSString *,id> * _Nullable stats) {
//        NSLog(@"[stats] local %@", stats);
//    }];
}

- (void)jitsiDidLeaveRemoteParticipant:(NSString *)participantID {
    [self removeRemoteTile:participantID];
    [self appendLog:[NSString stringWithFormat:@"canvas left: %@", participantID]];
    [[JitsiSDK shared] stopObservingParticipantStats:participantID];
}

- (void)jitsiDidStartRemoteScreenShare:(NSString *)participantID displayName:(NSString *)displayName {
    // The share canvas is already live here, so the tile can be found without waiting for
    // `jitsiDidJoinRemoteCanvas:`; in merged mode both lookups are nil and the participant's
    // own canvas already shows the share.
    JitsiSDK *sdk = [JitsiSDK shared];
    NSString *canvasID = [sdk screenShareCanvasIDForParticipant:participantID];
    UIView *shareView = [sdk screenShareCanvasViewForParticipant:participantID];
    UIView *host = canvasID.length > 0 ? self.tileHosts[canvasID] : nil;
    if (host) { [self.gridContainer bringSubviewToFront:host]; }
    [self appendLog:[NSString stringWithFormat:@"remote share started: %@ (%@) tile=%@ view=%@",
                     displayName.length > 0 ? displayName : participantID, participantID,
                     canvasID ?: @"merged", shareView ? @"yes" : @"no"]];
}

- (void)jitsiDidStopRemoteScreenShare:(NSString *)participantID {
    [self appendLog:[NSString stringWithFormat:@"remote share stopped: %@", participantID]];
}

/// Five updates a second per speaker. Only the sheet colours change; the gallery's speaking
/// rings are drawn by the SDK's canvas controllers.
- (void)jitsiDidUpdateAudioLevels:(NSDictionary<NSString *,NSNumber *> *)levels {
    if (self.peopleSheet.presentingViewController) {
        [self.peopleSheet updateLevels:levels];
    }
}

- (void)jitsiRemoteParticipant:(NSString *)participantID didChangeCameraMuted:(BOOL)muted {
    NSLog(@"[LJMeet] camera %@ %d", participantID, muted);
}

- (void)jitsiRemoteParticipant:(NSString *)participantID didChangeMicrophoneMuted:(BOOL)muted {
    NSLog(@"[LJMeet] microphone %@ %d", participantID, muted);
}

- (void)jitsiDidChangeConnectionQuality:(NSString *)participantID
                            displayName:(NSString *)displayName
                                  level:(NSInteger)level
                                summary:(NSString *)summary {
    NSLog(@"[LJMeet quality] p:%@ name:%@ level:%ld sumary:%@", participantID, displayName, level, summary);
}

- (void)jitsiDidEndMeetingWithReason:(enum JitsiMeetingEndReason)reason message:(NSString *)message {
    NSLog(@"[LJMeet] jitsiDidEndMeetingWithReason  %@",message);
}





#pragma mark - Screen state

- (void)refreshUI {
    JitsiSDK *sdk = [JitsiSDK shared];
    BOOL connected = sdk.isConnected;
    BOOL joined = sdk.isJoined;
    BOOL previewing = sdk.isPreviewing;
    BOOL prejoin = !joined && (previewing || self.previewPreparing);

    self.configScrollView.hidden = joined || prejoin;
    self.prejoinView.hidden = !prejoin;
    self.meetingView.hidden = !joined;
    [self.navigationController setNavigationBarHidden:(joined || prejoin) animated:NO];

    self.connectButton.enabled = !connected;
    self.serviceURLField.enabled = !connected;
    self.domainField.enabled = !connected;
    self.mucField.enabled = !connected;
    self.tokenField.enabled = !connected;
    self.connectedButtonsRow.hidden = !(connected && !joined && !previewing && !self.previewPreparing);
    self.disconnectButton.enabled = connected;

    if (joined) {
        [self showMeetingContent];
        [self startMeetingTimer];
        [self updateMeetingChrome];
        [self updateMeetingTimerLabel];
    } else if (prejoin) {
        [self stopMeetingTimer];
        [self attachLocalCanvasToHost:self.prejoinCanvasHost];
        [self updatePrejoinContent];
        [self updatePrejoinControls];
    } else {
        [self stopMeetingTimer];
        [self detachLocalCanvas];
        [self resetTiles];
        self.prejoinJoinButton.enabled = NO;
    }

    if (self.peopleSheet.presentingViewController) {
        [self.peopleSheet reloadWithSDK:sdk localName:[self localName]];
    }
    [self refreshBackgroundButton];
}

- (void)showMeetingContent {
    if (![self.tileOrder containsObject:@"local"]) {
        [self.tileOrder insertObject:@"local" atIndex:0];
    }
    self.meetingRoomLabel.text = [self currentRoom];
    [self attachLocalCanvasToHost:self.localTileHost];
    // The meeting screen was hidden, so the grid still has zero bounds until this pass;
    // tile frames are computed from those bounds.
    [self.view layoutIfNeeded];
    [self layoutVideoGrid];
}

- (void)updatePrejoinContent {
    JitsiSDK *sdk = [JitsiSDK shared];
    self.prejoinRoomLabel.text = [self currentRoom];
    self.prejoinNameLabel.text = [NSString stringWithFormat:@"Joining as %@", [self localName]];
    if (!sdk.isPreviewing) {
        self.prejoinHintLabel.text = @"Starting your camera…";
    } else {
        self.prejoinHintLabel.text =
            @"Nothing is sent until you join. Adjust your microphone and camera, then tap Join now.";
    }
    self.prejoinJoinButton.enabled = sdk.isConnected && sdk.isPreviewing && self.isPreviewPrepared;
}

- (void)updatePrejoinControls {
    JitsiSDK *sdk = [JitsiSDK shared];
    BOOL audioOn = sdk.isPreviewing ? !sdk.isAudioMuted : self.wantAudioOn;
    BOOL videoOn = sdk.isPreviewing ? !sdk.isVideoMuted : self.wantVideoOn;

    [self.prejoinMicButton setImage:SymbolImage(audioOn ? @"mic.fill" : @"mic.slash.fill")
                           forState:UIControlStateNormal];
    self.prejoinMicButton.backgroundColor = audioOn
        ? [UIColor colorWithWhite:1 alpha:0.16] : [UIColor systemRedColor];
    self.prejoinMicCaption.text = audioOn ? @"Mute" : @"Unmute";

    [self.prejoinCameraButton setImage:SymbolImage(videoOn ? @"video.fill" : @"video.slash.fill")
                              forState:UIControlStateNormal];
    self.prejoinCameraButton.backgroundColor = videoOn
        ? [UIColor colorWithWhite:1 alpha:0.16] : [UIColor systemRedColor];
    self.prejoinCameraCaption.text = videoOn ? @"Camera" : @"Camera off";

    self.prejoinFlipButton.enabled = sdk.isPreviewing;
    self.prejoinFlipButton.alpha = sdk.isPreviewing ? 1 : 0.4;
}

- (void)updateMeetingChrome {
    JitsiSDK *sdk = [JitsiSDK shared];
    NSUInteger count = sdk.participants.count + 1;
    self.meetingRoomLabel.text = [self currentRoom];
    self.meetingSubtitleLabel.text = [NSString stringWithFormat:@"%@ · %lu in the room",
                                      [self localName], (unsigned long)count];

    [self.micButton setImage:SymbolImage(sdk.isAudioMuted ? @"mic.slash.fill" : @"mic.fill")
                    forState:UIControlStateNormal];
    self.micButton.backgroundColor = sdk.isAudioMuted
        ? [UIColor systemRedColor] : [UIColor colorWithWhite:1 alpha:0.16];
    self.micCaption.text = sdk.isAudioMuted ? @"Unmute" : @"Mute";

    [self.cameraButton setImage:SymbolImage(sdk.isVideoMuted ? @"video.slash.fill" : @"video.fill")
                       forState:UIControlStateNormal];
    self.cameraButton.backgroundColor = sdk.isVideoMuted
        ? [UIColor systemRedColor] : [UIColor colorWithWhite:1 alpha:0.16];
    self.cameraCaption.text = sdk.isVideoMuted ? @"Start camera" : @"Camera";

    BOOL speaker = sdk.audioOutputRoute == JitsiAudioOutputRouteSpeaker;
    [self.routeButton setImage:SymbolImage(speaker ? @"speaker.wave.2.fill" : @"ear.fill")
                      forState:UIControlStateNormal];
    self.routeCaption.text = sdk.audioOutputRoute != JitsiAudioOutputRouteUnknown
        ? [[JitsiAudioOutputRoutes nameForRoute:sdk.audioOutputRoute] capitalizedString] : @"Audio";

    BOOL recording = sdk.isLocalRecording;
    [self.recordButton setImage:SymbolImage(recording ? @"stop.circle.fill" : @"record.circle")
                       forState:UIControlStateNormal];
    self.recordButton.backgroundColor = recording
        ? [UIColor systemRedColor] : [UIColor colorWithWhite:1 alpha:0.16];
    self.recordCaption.text = recording ? @"Stop rec" : @"Record";
    self.recordButton.enabled = sdk.isJoined && !self.recordingTransitioning;

    BOOL screenRecording = sdk.isScreenRecording;
    [self.screenButton setImage:SymbolImage(screenRecording ? @"stop.circle.fill" : @"viewfinder")
                       forState:UIControlStateNormal];
    self.screenButton.backgroundColor = screenRecording
        ? [UIColor systemRedColor] : [UIColor colorWithWhite:1 alpha:0.16];
    self.screenCaption.text = screenRecording ? @"Stop scr" : @"Screen";
    self.screenButton.enabled = sdk.isJoined && !self.recordingTransitioning;

    BOOL sharing = sdk.isScreenSharing;
    [self.screenShareButton setImage:SymbolImage(sharing ? @"rectangle.on.rectangle.fill"
                                                        : @"rectangle.on.rectangle")
                            forState:UIControlStateNormal];
    self.screenShareButton.backgroundColor = sharing
        ? [UIColor systemGreenColor] : [UIColor colorWithWhite:1 alpha:0.16];
    self.screenShareButton.enabled = sdk.isJoined && !self.screenShareTransitioning;

    self.leaveButton.enabled = sdk.isJoined;
}

- (void)startMeetingTimer {
    if (self.meetingTimer) { return; }
    __weak typeof(self) weakSelf = self;
    self.meetingTimer = [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) {
        [weakSelf updateMeetingTimerLabel];
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.meetingTimer forMode:NSRunLoopCommonModes];
    [self updateMeetingTimerLabel];
}

- (void)stopMeetingTimer {
    [self.meetingTimer invalidate];
    self.meetingTimer = nil;
    self.meetingTimerLabel.text = @"";
}

- (void)updateMeetingTimerLabel {
    JitsiSDK *sdk = [JitsiSDK shared];
    if (!sdk.isJoined) {
        self.meetingTimerLabel.text = @"";
        return;
    }
    NSNumber *remaining = sdk.meetingRemainingSeconds;
    if (remaining) {
        self.meetingTimerLabel.text =
            [NSString stringWithFormat:@"%@ left", FormatClock(remaining.doubleValue)];
        self.meetingTimerLabel.textColor = remaining.doubleValue <= 60
            ? [UIColor systemRedColor] : [UIColor colorWithWhite:1 alpha:0.85];
    } else if (sdk.meetingElapsedSeconds > 0) {
        self.meetingTimerLabel.text = FormatClock(sdk.meetingElapsedSeconds);
        self.meetingTimerLabel.textColor = [UIColor colorWithWhite:1 alpha:0.85];
    } else {
        self.meetingTimerLabel.text = @"";
    }
}

#pragma mark - UI helpers

- (UILabel *)sectionLabel:(NSString *)text {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    return label;
}

/// Segment order matches `selectedTransport` and `transportIndexForValue`: auto, bosh,
/// websocket — the same raw values the SDK takes.
- (NSString *)selectedTransport {
    switch (self.transportControl.selectedSegmentIndex) {
        case 1: return @"bosh";
        case 2: return @"websocket";
        default: return @"auto";
    }
}

- (NSInteger)transportIndexForValue:(NSString *)value {
    NSString *normalized = value.lowercaseString;
    if ([normalized isEqualToString:@"bosh"]) { return 1; }
    if ([normalized isEqualToString:@"websocket"]) { return 2; }
    if ([normalized isEqualToString:@"auto"]) { return 0; }
    return NSNotFound;
}

- (UISegmentedControl *)segmentedRowIn:(UIStackView *)stack
                                 title:(NSString *)title
                                 items:(NSArray<NSString *> *)items {
    UILabel *label = [[UILabel alloc] init];
    label.text = title;
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    label.textColor = [UIColor secondaryLabelColor];
    [stack addArrangedSubview:label];

    UISegmentedControl *control = [[UISegmentedControl alloc] initWithItems:items];
    control.selectedSegmentIndex = 0;
    [stack addArrangedSubview:control];
    return control;
}

- (UITextField *)fieldRowIn:(UIStackView *)stack
                      title:(NSString *)title
                placeholder:(NSString *)placeholder
                       text:(NSString *)text {
    UILabel *label = [[UILabel alloc] init];
    label.text = title;
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    label.textColor = [UIColor secondaryLabelColor];
    [stack addArrangedSubview:label];

    UITextField *field = [[UITextField alloc] init];
    field.text = text;
    field.placeholder = placeholder;
    field.borderStyle = UITextBorderStyleRoundedRect;
    field.clearButtonMode = UITextFieldViewModeWhileEditing;
    field.returnKeyType = UIReturnKeyNext;
    field.delegate = self;
    [field.heightAnchor constraintEqualToConstant:38].active = YES;
    [stack addArrangedSubview:field];
    return field;
}

- (UISwitch *)switchRowIn:(UIStackView *)stack title:(NSString *)title isOn:(BOOL)isOn {
    UILabel *label = [[UILabel alloc] init];
    label.text = title;
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    label.numberOfLines = 0;

    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = isOn;

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, toggle]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 12;
    [stack addArrangedSubview:row];
    return toggle;
}

- (UIButton *)buttonRowIn:(UIStackView *)stack
                    title:(NSString *)title
                   action:(SEL)action
                prominent:(BOOL)prominent {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    if (prominent) {
        button.backgroundColor = [UIColor systemBlueColor];
        [button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    } else {
        button.layer.borderWidth = 1;
        button.layer.borderColor = [UIColor systemBlueColor].CGColor;
    }
    button.layer.cornerRadius = 10;
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [stack addArrangedSubview:button];
    return button;
}

- (UIButton *)buttonIn:(UIStackView *)stack
                 title:(NSString *)title
                action:(SEL)action
             prominent:(BOOL)prominent {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    if (prominent) {
        button.backgroundColor = [UIColor systemBlueColor];
        [button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    } else {
        button.layer.borderWidth = 1;
        button.layer.borderColor = [UIColor systemBlueColor].CGColor;
    }
    button.layer.cornerRadius = 8;
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:40].active = YES;
    [stack addArrangedSubview:button];
    return button;
}

#pragma mark - Helpers

- (NSString *)localName {
    NSString *name = [self trimmed:self.displayNameField.text];
    return name.length > 0 ? name : @"You";
}

- (NSString *)currentRoom {
    NSString *room = [self trimmed:self.roomField.text];
    return room.length > 0 ? room : kDefaultRoom;
}

/// Persists the room that is about to be joined, so the next launch starts from it instead of
/// from the test room baked into `kDefaultRoom`.
- (void)rememberRoom {
    NSString *room = [self trimmed:self.roomField.text];
    if (room.length == 0) { return; }
    [[NSUserDefaults standardUserDefaults] setObject:room forKey:@"demoRoom"];
}

- (void)reportFailure:(NSString *)operation error:(NSError *)error {
    NSString *message = [NSString stringWithFormat:@"%@ failed: %@", operation, error.localizedDescription];
    [self appendLog:message];
    self.statusLabel.text = message;
    [self refreshUI];
    if (!self.meetingView.hidden) {
        [self alert:message];
    }
}

- (void)appendLog:(NSString *)line {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"HH:mm:ss";
        NSString *stamp = [formatter stringFromDate:[NSDate date]];

        NSMutableArray<NSString *> *lines =
            [[self.logView.text componentsSeparatedByString:@"\n"] mutableCopy] ?: [NSMutableArray array];
        [lines addObject:[NSString stringWithFormat:@"%@ %@", stamp, line]];
        if (lines.count > kMaxLogLines) {
            [lines removeObjectsInRange:NSMakeRange(0, lines.count - kMaxLogLines)];
        }
        self.logView.text = [lines componentsJoinedByString:@"\n"];
        // Mirrored to the console so `simctl launch --console-pty` can check a scripted run.
        NSLog(@"[demo] %@", line);

        NSRange end = NSMakeRange(self.logView.text.length, 0);
        [self.logView scrollRangeToVisible:end];
        if (self.logSheet.presentingViewController) {
            [self.logSheet setLogText:self.logView.text];
        }
    });
    
}

- (void)alert:(NSString *)message {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:nil
                                            message:message
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSString *)trimmed:(NSString *)value {
    return [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
}

- (NSString *)normalizedServiceURL:(NSString *)input {
    if (input.length == 0) {
        return input;
    }
    if ([input rangeOfString:@"://"].location != NSNotFound) {
        return input;
    }
    return [@"wss://" stringByAppendingString:input];
}

- (NSString *)hostFromServiceURL:(NSString *)serviceURL {
    NSURLComponents *components = [NSURLComponents componentsWithString:serviceURL];
    if (components.host.length == 0) {
        return serviceURL;
    }
    if (components.port != nil) {
        return [NSString stringWithFormat:@"%@:%@", components.host, components.port];
    }
    return components.host;
}

- (NSString *)jsonString:(NSDictionary<NSString *,id> *)payload {
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload ?: @{} options:0 error:&error];
    if (!data || error) {
        return [payload description];
    }
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"{}";
}

#pragma mark - UITextFieldDelegate

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

#pragma mark - App lifecycle

- (void)appDidBecomeActive {
    [[JitsiSDK shared] setAppActive:YES];
}

- (void)appDidEnterBackground {
    [[JitsiSDK shared] setAppActive:NO];
}

- (void)dealloc {
    [_meetingTimer invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    if ([JitsiSDK shared].delegate == self) {
        [JitsiSDK shared].delegate = nil;
    }
}

@end
