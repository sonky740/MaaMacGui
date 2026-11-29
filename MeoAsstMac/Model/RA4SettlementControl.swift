import Foundation
import SwiftUI

@MainActor
final class RA4SettlementControl: ObservableObject {
    @Published private(set) var taskID: Int32?
    @Published private(set) var pending = false
    private var handle: MAAHandle?
    private var timeout: Task<Void, Never>?
    private var profile = ""

    func prepare(profile: String) {
        reset()
        self.profile = profile
    }

    private func reset() {
        timeout?.cancel()
        timeout = nil
        taskID = nil
        handle = nil
        pending = false
    }

    func receive(_ message: MaaMessage, from source: MAAHandle, model: MAAViewModel) {
        guard let id: Int32 = try? message.details["taskid"] else { return }
        let what = (try? message.details["what"] as String) ?? ""
        if message.code == .SubTaskExtraInfo, what == "RA4SettlementAvailable", model.clientChannel == .YoStarKR {
            reset()
            taskID = id
            handle = source
            return
        }
        guard taskID == id, source === handle else { return }
        if message.code == .SubTaskExtraInfo && what == "RA4SettlementConfirmed" {
            model.logInfo(verbatim: "RA-4 정산을 확인했습니다. 이번 판으로 종료합니다.")
            reset()
        } else if message.code == .SubTaskExtraInfo && what == "RA4SettlementUnconfirmed"
                    || [.TaskChainError, .TaskChainStopped, .TaskChainCompleted, .AllTasksCompleted].contains(message.code) {
            end(source, model: model)
        }
    }

    func end(_ source: MAAHandle, model: MAAViewModel) {
        guard source === handle else { return }
        if pending { model.logWarn(verbatim: "RA-4 정산을 확인하지 못해 자동 운용을 중지했습니다.") }
        reset()
    }

    func request(using model: MAAViewModel) async {
        guard let taskID, let handle, !pending else { return }
        pending = true
        do {
            try model.unattended.holdAfterSettlement(profile: profile)
            guard await handle.requestSettlementStop(taskID: taskID) else {
                guard self.taskID == taskID, self.handle === handle else { return }
                model.logWarn(verbatim: "RA-4 작업이 바뀌어 정산 후 종료 요청을 적용하지 못했습니다.")
                reset()
                return
            }
            guard self.taskID == taskID, self.handle === handle else { return }
            model.logInfo(verbatim: "이번 RA-4 판의 정산을 기다립니다. 이 프로필의 예약은 직접 작업을 시작할 때까지 보류합니다.")
            timeout = Task { [weak self, weak model] in
                do { try await Task.sleep(for: .seconds(900)) } catch { return }
                guard let self, let model, self.taskID == taskID, self.handle === handle else { return }
                model.logWarn(verbatim: "15분 동안 RA-4 정산을 확인하지 못했습니다. 자동 운용을 중지합니다.")
                do { try await model.stop(source: "정산 후 종료", reason: "15분 동안 RA-4 정산을 확인하지 못했습니다.") }
                catch { model.logError(verbatim: error.localizedDescription) }
            }
        } catch {
            model.logError(verbatim: "정산 후 종료 요청을 적용하지 못했습니다. 작업을 중지합니다.")
            guard self.taskID == taskID, self.handle === handle else { return }
            do { try await model.stop(source: "정산 후 종료", reason: "정산 후 종료 요청을 저장하지 못했습니다.") }
            catch { model.logError(verbatim: error.localizedDescription) }
        }
    }
}

struct RA4SettlementStopButton: View {
    @ObservedObject var control: RA4SettlementControl
    @EnvironmentObject private var model: MAAViewModel

    var body: some View {
        if control.taskID != nil {
            Button {
                Task { await control.request(using: model) }
            } label: {
                Label(control.pending ? "정산 대기 중" : "이번 판 정산 후 종료", systemImage: "stop.circle")
            }
            .help(control.pending ? "RA-4 정산을 기다리고 있습니다." : "RA-4 정산 후 다음 작업과 자동 복구를 중지합니다. 직접 시작하면 이 프로필의 예약을 재개합니다.")
            .disabled(control.pending)
        }
    }
}
