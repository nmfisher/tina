/// The `tina/browser` plugin: browser automation tools the model uses to
/// navigate, read and act on web pages.
///
/// ```dart
/// BrowserPlugin(
///   launcher: launchChrome,
///   authorize: (permission) => askTheSession(permission),
///   domainPolicy: DomainPolicy.fromSetting(settingText),
/// )
/// ```
///
/// The transport is hand-rolled CDP on dart:io against a headless Chrome
/// the plugin launches with a throwaway profile; snapshots are
/// accessibility outlines with stable element refs, never raw DOM; and no
/// JavaScript ever evaluates in the page. When no browser binary is
/// present the plugin advertises no tools.
library;

export 'src/a11y_outline.dart'
    show
        OutlineEntry,
        RefMap,
        Snapshot,
        buildOutline,
        isInputishRole,
        isSensitiveNode,
        looksSensitive;
export 'src/browser_controller.dart' show BrowserController;
export 'src/browser_tools.dart' show BrowserTools;
export 'src/cdp_transport.dart'
    show
        BrowserUnavailableException,
        CdpConnection,
        CdpError,
        DevToolsHttp,
        LaunchedBrowser,
        BrowserLaunchOptions,
        ChromeLauncher,
        launchChrome,
        resolveBrowserBinary;
export 'src/domain_policy.dart' show DomainPattern, DomainPolicy, hostOf;
export 'src/plugin.dart'
    show BrowserAuthorizer, BrowserPermission, BrowserPlugin;
