import TexoCore
import SwiftUI

@MainActor
final class AgentLaunch: ObservableObject, Identifiable {
    let id: UUID
    let toolID: String
    let tools: AgentTools
    let directory: String
    @Published private(set) var checking = false
    @Published private(set) var launching = false
    @Published private(set) var needsAttention = false
    private(set) var cancelled = false
    private(set) var completed = false
    private var checkAgain = false
    private let proceed: @MainActor () async -> Void
    private let onCancel: @MainActor () -> Void

    init(id: UUID = UUID(), toolID: String, tools: AgentTools, directory: String,
         onCancel: @escaping @MainActor () -> Void = {}, proceed: @escaping @MainActor () async -> Void) {
        self.id = id
        self.onCancel = onCancel
        self.toolID = toolID
        self.tools = tools
        self.directory = directory
        self.proceed = proceed
    }

    func checkAndContinue() async {
        guard !launching, !cancelled, !completed else { return }
        guard !checking else { checkAgain = true; return }
        checking = true
        let ready = await tools.readyForLaunch(toolID)
        checking = false
        guard !cancelled else { return }
        guard ready else {
            if checkAgain {
                checkAgain = false
                await checkAndContinue()
            } else {
                needsAttention = true
            }
            return
        }
        launching = true
        await proceed()
        completed = true
        launching = false
    }

    func cancel() {
        guard !completed, !cancelled else { return }
        cancelled = true
        onCancel()
    }
}

struct AgentLaunchPresentation: View {
    @ObservedObject var launch: AgentLaunch
    let dismiss: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .sheet(isPresented: Binding(
                get: { launch.needsAttention },
                set: { if !$0 { launch.cancel(); dismiss() } }
            )) {
                AgentLaunchSheet(launch: launch, tools: launch.tools, dismiss: dismiss)
            }
    }
}

struct AgentLaunchSheet: View {
    @ObservedObject var launch: AgentLaunch
    @ObservedObject var tools: AgentTools
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.regular) {
            Text(L10n.tr("New %@ session", AgentToolRow.fallbackName(launch.toolID)))
                .font(.title3.weight(.semibold))
            Text("\(tools.location) · \(launch.directory.isEmpty ? "家目录" : launch.directory)")
                .font(.callout).foregroundStyle(AppTheme.mutedText)
                .textSelection(.enabled)
            if launch.checking || launch.launching {
                HStack(spacing: DesignTokens.Space.small) {
                    ProgressView().controlSize(.small)
                    Text(launch.launching ? L10n.tr("Creating session…") : L10n.tr("Checking whether the agent is installed…"))
                }
            } else if let failure = tools.checkFailure {
                Text(L10n.tr("Check failed: %@", failure))
                    .font(.callout).foregroundStyle(AppTheme.stateFailed)
                    .textSelection(.enabled)
                Button("Check Again") { Task { await launch.checkAndContinue() } }
            } else {
                AgentToolBanner(toolID: launch.toolID, afterInstall: L10n.tr("Continue creating the session after the check"),
                                checksOnAppear: false, tools: tools)
                Text(L10n.tr("Once installed, session creation will continue in this directory."))
                    .font(.callout).foregroundStyle(AppTheme.mutedText)
            }
            HStack {
                if tools.checkFailure == nil {
                    Button("Check Again") { Task { await launch.checkAndContinue() } }
                        .disabled(launch.checking || launch.launching || tools.isRunning(launch.toolID))
                }
                Spacer()
                Button("Cancel") { launch.cancel(); dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(launch.launching)
            }
        }
        .padding(24)
        .frame(width: 620, alignment: .leading)
        .background(AppTheme.canvas)
        .onChange(of: tools.jobs[launch.toolID]?.phase) { _, phase in
            if phase == .succeeded { Task { await launch.checkAndContinue() } }
        }
        .onChange(of: tools.statuses[launch.toolID]?.installed) { _, installed in
            if installed == true { Task { await launch.checkAndContinue() } }
        }
        .onDisappear { launch.cancel() }
    }
}
