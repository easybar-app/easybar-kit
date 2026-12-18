import AppKit
import EasyBarShared
import Foundation
import SwiftTOMLEdit

/// Main-actor app shell responsible for UI lifecycle and startup wiring.
@MainActor
final class AppController {
  /// Logger used for app-shell diagnostics.
  private let logger: ProcessLogger
  /// Product identity supplied by the frontend executable.
  private let identity: EasyBarApplicationIdentity
  /// Factory that constructs the concrete macOS frontend.
  private let surfaceFactory: EasyBarSurfaceFactory
  /// Explicit app-wide service graph bootstrapped during startup wiring.
  private let services: AppServices
  /// Public rendering facade shared with the concrete frontend.
  private let presentationModel: EasyBarPresentationModel
  /// Coordinates runtime startup, refresh, reload, and shutdown.
  private let runtimeCoordinator: RuntimeCoordinator
  /// Callback used to ask the app delegate to start graceful termination.
  private let requestAppTermination: () -> Void
  /// Logs one-time startup diagnostics for support and troubleshooting.
  private let startupDiagnostics: AppStartupDiagnostics
  /// Installs the generated Lua editor stub for widget authoring.
  private let widgetEditorStubInstaller: WidgetEditorStubInstaller
  /// Converts process signals into graceful termination requests.
  private lazy var signalHandler = AppSignalHandler(logger: logger.child("signals")) {
    [weak self] in
    self?.requestAppTermination()
  }

  /// Shared placement editor for this application's supported widgets.
  private let widgetManager = WidgetManager()

  /// Whether the app shell has completed startup.
  private var started = false
  /// Shared shutdown task used to avoid duplicate cleanup.
  private var shutdownTask: Task<Void, Never>?
  /// Task that waits for graceful shutdown before terminating AppKit.
  private var terminationRequestTask: Task<Void, Never>?
  /// Concrete frontend currently presenting the shared widget runtime.
  private var surfaceController: (any EasyBarSurfaceController)?
  /// Persistent controller shown in the macOS menu bar.
  private var menuBarController: MenuBarController?
  /// Whether the bar runtime is currently available to user actions.
  private var barRuntimeState = EasyBarRuntimeState.stopped
  /// Serializes user-requested start, stop, and restart transitions.
  private var barLifecycleTask: Task<Void, Never>?
  /// Observer token for runtime config reload completion notifications.
  private var configReloadObserver: NSObjectProtocol?

  /// Presenter for config load errors and non-fatal warnings.
  private let configErrorWindowController = ConfigErrorWindowController()
  /// Prevents multiple EasyBar instances from running at once.
  private let instanceGuard: SingleInstanceGuard

  /// Creates the app shell with its process logger.
  init(
    logger: ProcessLogger,
    identity: EasyBarApplicationIdentity,
    surfaceFactory: @escaping EasyBarSurfaceFactory,
    requestAppTermination: @escaping () -> Void
  ) {
    let services = AppServices.bootstrap(
      logger: logger.child("services"),
      builtInSurfacePolicy: identity.builtInSurfacePolicy,
      cliName: identity.processName
    )
    let presentationModel = EasyBarPresentationModel(
      logger: logger.child("presentation"),
      services: services
    )
    let instanceGuard = SingleInstanceGuard()

    self.logger = logger
    self.identity = identity
    self.surfaceFactory = surfaceFactory
    self.requestAppTermination = requestAppTermination
    self.services = services
    self.presentationModel = presentationModel
    self.instanceGuard = instanceGuard
    self.runtimeCoordinator = RuntimeCoordinator(
      logger: logger.child("runtime"),
      services: services,
      rebindInstanceLock: { directory in
        AppShellSupport.acquireInstanceLock(
          instanceGuard: instanceGuard,
          processName: identity.processName,
          directory: directory,
          logger: logger,
          acquireMessage: "easybar rebound instance lock",
          alreadyRunningMessage: "easybar lock rebind found another running instance",
          failureMessage: "easybar failed to rebind instance lock",
        )
      }
    )
    self.startupDiagnostics = AppStartupDiagnostics(
      logger: logger.child("diagnostics"),
      processName: identity.processName
    )
    self.widgetEditorStubInstaller = WidgetEditorStubInstaller(logger: logger.child("editor_stub"))
  }

  /// Starts the app shell and the actor-owned runtime.
  @discardableResult
  func start() -> Bool {
    guard !started else {
      logger.debug("AppController.start skipped because app is already started")
      return true
    }

    started = true

    let initialConfigError = services.config.loadInitialState()
    configureLogging()
    logger.debug("process logging configured")
    logger.info(
      "frontend built-in surface policy",
      .field("policy", identity.builtInSurfacePolicy.rawValue)
    )

    if let error = initialConfigError {
      logger.error(
        "initial config load failed",
        .field("config_path", services.config.configPath),
        .field("error", "\(error)")
      )
    } else {
      logger.info(
        "initial config loaded",
        .field("config_path", services.config.configPath)
      )
    }

    logger.debug("applying runtime configuration")
    services.applyRuntimeConfiguration(services.config.snapshot())

    guard acquireInstanceLock() else {
      started = false
      return false
    }

    NSApp.setActivationPolicy(.accessory)
    logger.debug("activation policy set to accessory")

    startupDiagnostics.logStartup(services: services)
    startupDiagnostics.validateRequiredFonts()
    installWidgetEditorStub()

    let menuStateProvider = makeMenuStateProvider()
    let menuFactory = makeMenuFactory(stateProvider: menuStateProvider)
    setupSurfaceController(menuFactory: menuFactory)
    setupMenuBarController(menuFactory: menuFactory)
    logger.debug("bar window presented")

    installConfigReloadObserver()
    updateConfigIssueWindow()
    signalHandler.start()
    logger.debug("signal handler started")

    runBarLifecycleTransition(finalState: .running) { [weak self] in
      await self?.runtimeCoordinator.start()
    }
    logger.debug("runtime coordinator start scheduled")

    return true
  }

  /// Acquires the single-instance lock for the main EasyBar process.
  private func acquireInstanceLock() -> Bool {
    AppShellSupport.acquireInstanceLock(
      instanceGuard: instanceGuard,
      processName: identity.processName,
      directory: services.config.lockDirectory,
      logger: logger,
      acquireMessage: "easybar acquired instance lock",
      alreadyRunningMessage: "easybar already running",
      failureMessage: "easybar failed to acquire instance lock",
    )
  }

  /// Stops the actor-owned runtime.
  func stop() {
    _ = ensureShutdownTask()
  }

  /// Stops the actor-owned runtime and waits for cleanup to finish.
  func stopAndWait() async {
    guard let shutdownTask = ensureShutdownTask() else { return }

    await shutdownTask.value
    self.shutdownTask = nil
  }

  /// Requests graceful shutdown, then calls the completion once cleanup is complete.
  func requestTermination(completion: @escaping @MainActor () -> Void) {
    guard terminationRequestTask == nil else { return }

    terminationRequestTask = Task { [weak self] in
      guard let self else { return }

      await self.completeTerminationRequest(completion: completion)
    }
  }

  /// Completes graceful shutdown before handing control back to AppKit termination.
  private func completeTerminationRequest(completion: @escaping @MainActor () -> Void) async {
    await stopAndWait()

    await MainActor.run {
      terminationRequestTask = nil
      completion()
    }
  }

  /// Applies all UI-side work required after a config reload.
  func handlePostConfigReloadUI() {
    installWidgetEditorStub()
    surfaceController?.reloadLayout()
    menuBarController?.setVisible(services.configSnapshotStore.snapshot.app.showMenuBarIcon)
    updateConfigIssueWindow()
  }

  /// Observes runtime config reload completion so UI stays in sync.
  private func installConfigReloadObserver() {
    guard configReloadObserver == nil else { return }

    configReloadObserver = NotificationCenter.default.addObserver(
      forName: .easyBarConfigReloadDidFinish,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.handlePostConfigReloadUI()
      }
    }
  }

  /// Keeps the config issue window in sync with load failures and active warnings.
  func updateConfigIssueWindow() {
    let reload: () -> Void = { [weak self] in
      guard let self else { return }

      Task {
        await self.runtimeCoordinator.reloadConfig()
      }
    }

    if let failureState = services.config.loadFailureState {
      configErrorWindowController.present(
        failureState: failureState,
        configPath: services.config.configPath,
        onReload: reload
      )
      return
    }

    let warnings = services.config.configWarnings
    guard !warnings.isEmpty else {
      configErrorWindowController.close()
      return
    }

    for warning in warnings {
      logger.warn(
        "config warning",
        .field("config_path", services.config.configPath),
        .field("warning", warning)
      )
    }

    configErrorWindowController.present(
      warnings: warnings,
      configPath: services.config.configPath,
      onReload: reload
    )
  }

  /// Configures file logging from the current app config.
  private func configureLogging() {
    AppShellSupport.configureLogging(
      logger: logger,
      minimumLevel: services.config.loggingLevel,
      fileLoggingEnabled: services.config.loggingEnabled,
      loggingDirectory: services.config.loggingDirectory,
      logFileName: identity.logFileName
    )
  }

  /// Creates and presents the concrete frontend selected by the executable.
  private func setupSurfaceController(menuFactory: EasyBarMenuFactory) {
    let context = EasyBarSurfaceContext(
      logger: logger.child("surface"),
      presentationModel: presentationModel,
      barContextMenuBuilder: { showDeveloperSection in
        menuFactory.makeMenu(
          groups: EasyBarMenuGroup.barContext,
          showDeveloperSection: showDeveloperSection
        )
      }
    )
    let controller = surfaceFactory(context)
    controller.present()
    surfaceController = controller
  }

  /// Creates menu state provider.
  private func makeMenuStateProvider() -> BarContextMenuStateProvider {
    BarContextMenuStateProvider(
      nativeWiFiStore: services.nativeWiFiStore,
      nativeMonthCalendarStore: services.nativeMonthCalendarStore,
      nativeUpcomingCalendarStore: services.nativeUpcomingCalendarStore,
      monthCalendarAgentClient: services.monthCalendarAgentClient,
      upcomingCalendarAgentClient: services.upcomingCalendarAgentClient,
      networkAgentClient: services.networkAgentClient
    )
  }

  /// Creates the shared native menu factory.
  private func makeMenuFactory(stateProvider: BarContextMenuStateProvider) -> EasyBarMenuFactory {
    EasyBarMenuFactory(
      logger: logger.child("menu"),
      configStore: services.configSnapshotStore,
      actions: EasyBarMenuActions(
        start: { [weak self] in self?.startBar() },
        stop: { [weak self] in self?.stopBar() },
        restart: { [weak self] in self?.restartBar() },
        refresh: { [weak self] in self?.refreshRuntime() },
        reloadConfig: { [weak self] in self?.reloadConfig() },
        restartLuaRuntime: { [weak self] in self?.restartLuaRuntime() },
        restartCalendarAgent: { [weak self] in self?.restartCalendarAgent() },
        restartNetworkAgent: { [weak self] in self?.restartNetworkAgent() },
        selectTheme: { [weak self] name in self?.selectTheme(name) },
        manageWidgets: { [weak self] in self?.manageWidgets() },
        setNativeWidgetEnabled: { [weak self] key, enabled in
          self?.setNativeWidgetEnabled(key, enabled: enabled)
        },
        setLogLevel: { [weak self] level in self?.setLogLevel(level) },
        quit: { [weak self] in self?.requestAppTermination() }
      ),
      stateProvider: stateProvider,
      frontendDisplayName: identity.displayName,
      builtInSurfacePolicy: identity.builtInSurfacePolicy,
      runtimeState: { [weak self] in self?.barRuntimeState ?? .stopped }
    )
  }

  /// Creates the controller icon that survives bar-runtime shutdown.
  private func setupMenuBarController(menuFactory: EasyBarMenuFactory) {
    let controller = MenuBarController(menuFactory: menuFactory)
    controller.setVisible(services.configSnapshotStore.snapshot.app.showMenuBarIcon)
    menuBarController = controller
  }

  /// Resumes the runtime before presenting its widgets.
  private func startBar() {
    runBarLifecycleTransition(finalState: .running) { [weak self] in
      guard let self else { return }
      await self.runtimeCoordinator.start()
      guard self.started else { return }

      self.surfaceController?.present()
    }
  }

  /// Hides the surface while the runtime stops.
  private func stopBar() {
    runBarLifecycleTransition(finalState: .stopped) { [weak self] in
      guard let self else { return }

      self.surfaceController?.hide()
      await self.runtimeCoordinator.stop()
    }
  }

  /// Keeps the surface hidden until the replacement runtime is ready.
  private func restartBar() {
    runBarLifecycleTransition(finalState: .running) { [weak self] in
      guard let self else { return }

      self.surfaceController?.hide()
      await self.runtimeCoordinator.stop()
      guard self.started else { return }

      await self.runtimeCoordinator.start()
      guard self.started else { return }

      self.surfaceController?.present()
    }
  }

  /// Serializes runtime and surface changes so rejected requests have no UI side effects.
  private func runBarLifecycleTransition(
    finalState: EasyBarRuntimeState,
    operation: @escaping @MainActor () async -> Void
  ) {
    guard started, barLifecycleTask == nil else { return }

    barRuntimeState = .transitioning
    barLifecycleTask = Task { [weak self] in
      guard let self else { return }
      defer { self.barLifecycleTask = nil }
      guard self.started else { return }

      await operation()
      guard self.started else { return }

      self.barRuntimeState = finalState
    }
  }

  /// Refreshes runtime state.
  private func refreshRuntime() {
    Task { await runtimeCoordinator.refreshRuntime() }
  }

  /// Reloads config.
  private func reloadConfig() {
    Task { await runtimeCoordinator.reloadConfig() }
  }

  /// Restarts Lua runtime.
  private func restartLuaRuntime() {
    Task { await runtimeCoordinator.restartLuaRuntime() }
  }

  /// Selects the active theme.
  private func selectTheme(_ name: String?) {
    guard let name else {
      Task { await runtimeCoordinator.reloadConfig() }
      return
    }
    let persistence = ConfigPersistence(
      configPath: services.configSnapshotStore.snapshot.app.configPath,
      logger: logger.child("theme.config_persistence")
    )
    guard
      persistence.apply([
        TOMLEdit(path: ["theme", "name"], value: .string(name))
      ])
    else { return }
    Task { await runtimeCoordinator.reloadConfig() }
  }

  /// Opens a draft using the same widget policy as the quick toggles.
  private func manageWidgets() {
    let snapshot = services.configSnapshotStore.snapshot
    widgetManager.present(
      title: identity.displayName,
      rows: snapshot.builtins.widgetPlacements(for: identity.builtInSurfacePolicy),
      model: presentationModel, widgetsPath: snapshot.app.widgetsPath
    ) { [weak self] rows in
      guard let self else { return "The application is closing." }
      return self.saveWidgetPlacements(rows)
    }
  }

  /// Rejects stale placements and incomplete input before starting an atomic edit.
  private func saveWidgetPlacements(_ rows: [WidgetPlacementDraft]) -> String? {
    guard barRuntimeState == .running else { return "Start the bar before saving changes." }
    guard services.config.loadFailureState == nil else {
      return "Fix the configuration error and reload before saving widget settings."
    }

    let current = services.configSnapshotStore.snapshot.builtins
      .widgetPlacements(for: identity.builtInSurfacePolicy)
    guard rows.elementsEqual(current, by: { $0.matchesSource($1) }) else {
      return "Widget settings changed. Reopen Manage Widgets to load the latest settings."
    }

    var edits: [TOMLEdit] = []
    for row in rows {
      guard let changes = row.edits else { return "Check the order for " + row.title + "." }
      edits.append(contentsOf: changes)
    }
    guard persistWidgetEdits(edits) else {
      return "Could not save widget settings. Check the configuration file and its permissions."
    }
    return nil
  }

  /// Applies one menu toggle using the same persistence path as the editor.
  private func setNativeWidgetEnabled(_ key: String, enabled: Bool) {
    _ = persistWidgetEdits([TOMLEdit(path: ["builtins", key, "enabled"], value: .bool(enabled))])
  }

  /// Persists changed fields together and requests a single runtime reload.
  private func persistWidgetEdits(_ edits: [TOMLEdit]) -> Bool {
    let persistence = ConfigPersistence(
      configPath: services.configSnapshotStore.snapshot.app.configPath,
      logger: logger.child("native_widgets.config_persistence")
    )
    guard persistence.apply(edits) else { return false }

    reloadConfig()
    return true
  }

  /// Sets log level.
  private func setLogLevel(_ level: ProcessLogLevel) {
    let persistence = ConfigPersistence(
      configPath: services.configSnapshotStore.snapshot.app.configPath,
      logger: logger.child("logging.config_persistence")
    )
    guard
      persistence.apply([
        TOMLEdit(path: ["logging", "level"], value: .string(level.rawValue))
      ])
    else { return }

    let environmentOverride = ProcessLogLevel.normalized(
      ProcessInfo.processInfo.environment[SharedEnvironmentKeys.loggingLevel]
    )
    if let environmentOverride {
      logger.info(
        "persisted log level changed to \(level.rawValue)",
        .field("effective_level", environmentOverride.rawValue),
        .field("override", SharedEnvironmentKeys.loggingLevel)
      )
    } else {
      services.configSnapshotStore.applyLoggingLevelOverride(level)
      logger.setMinimumLevel(level)
      logger.info("runtime log level changed to \(level.rawValue)")
    }

    Task { await runtimeCoordinator.reloadConfig() }
  }

  /// Restarts calendar agent.
  private func restartCalendarAgent() {
    let socketPath = services.configSnapshotStore.snapshot.calendarAgent.socketPath
    restartAgent(name: "calendar") {
      try AgentRestartClient.restartCalendarAgent(socketPath: socketPath)
    }
  }

  /// Restarts network agent.
  private func restartNetworkAgent() {
    let socketPath = services.configSnapshotStore.snapshot.networkAgent.socketPath
    restartAgent(name: "network") {
      try AgentRestartClient.restartNetworkAgent(socketPath: socketPath)
    }
  }

  /// Runs one acknowledged helper-agent restart away from the main actor.
  private func restartAgent(
    name: String,
    operation: @escaping @Sendable () throws -> Void
  ) {
    Task.detached { [logger] in
      do {
        try operation()
        logger.info("\(name) agent restart acknowledged")
      } catch {
        logger.error("\(name) agent restart failed", .field("error", "\(error)"))
      }
    }
  }

  /// Installs the bundled Lua editor stub into the configured editor-stub path.
  private func installWidgetEditorStub() {
    widgetEditorStubInstaller.install(stubPath: services.config.widgetEditorStubPath)
  }

  /// Starts one shared shutdown task when the app is still running.
  private func ensureShutdownTask() -> Task<Void, Never>? {
    if let shutdownTask {
      return shutdownTask
    }

    guard started else { return nil }
    started = false
    barRuntimeState = .transitioning

    logger.info("\(identity.processName) shutting down")
    signalHandler.stop()
    widgetManager.close()
    surfaceController?.stop()
    let pendingBarLifecycleTask = barLifecycleTask
    let shutdownTask = Task { [runtimeCoordinator] in
      await pendingBarLifecycleTask?.value
      await runtimeCoordinator.stop()
    }

    self.shutdownTask = shutdownTask
    return shutdownTask
  }
}
