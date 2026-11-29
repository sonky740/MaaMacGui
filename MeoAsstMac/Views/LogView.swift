//
//  LogView.swift
//  MAA
//
//  Created by hguandl on 16/4/2023.
//

import SwiftUI

struct LogView: View {
    @Environment(NewViewModel.self) private var newModel

    @State private var showingStops = false
    @State private var selectedStop: UUID?

    private func showStops(_ id: UUID?) {
        selectedStop = id
        showingStops = true
    }

    var body: some View {
        ScrollViewReader { proxy in
            Table(newModel.logs) {
                TableColumn("时间", value: \.date.maaGuiLogFormat)
                    .width(min: 100, ideal: 125, max: 150)
                TableColumn("信息") { log in
                    if let id = log.stopRecordID,
                       newModel.stopHistory.records.contains(where: { $0.id == id }) {
                        Button(log.content) { showStops(id) }
                            .buttonStyle(.link)
                            .help("멈춘 이유 보기")
                    } else {
                        Text(log.content)
                            .textSelection(.enabled)
                            .foregroundStyle(log.color.textColor)
                            .lineLimit(nil)
                    }
                }
                .width(min: 100, ideal: 300)
            }
            .toolbar {
                @Bindable var newModel = newModel
                Button {
                    showStops(newModel.stopHistory.records.first?.id)
                } label: {
                    Label("멈춘 이유 보기", systemImage: "clock.arrow.circlepath")
                }
                .help("최근 중지 기록 5건")
                Toggle(isOn: $newModel.trackTail) {
                    Label("现在", systemImage: "arrow.down.to.line")
                }
                .help("自动滚动到底部")
            }
            .sheet(isPresented: $showingStops) {
                StopHistoryView(history: newModel.stopHistory, selection: $selectedStop)
            }
            .onChange(of: newModel.logs) { _, newValue in
                if newModel.trackTail {
                    withAnimation {
                        proxy.scrollTo(newValue.last?.id ?? UUID())
                    }
                }
            }
            .onChange(of: newModel.trackTail) {
                if $1 {
                    withAnimation {
                        proxy.scrollTo(newModel.logs.last?.id ?? UUID())
                    }
                }
            }
        }
    }
}

struct LogView_Previews: PreviewProvider {
    static var previews: some View {
        LogView().environment(NewViewModel(parent: MAAViewModel()))
    }
}

private struct StopHistoryView: View {
    let history: StopHistory
    @Binding var selection: UUID?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("멈춘 이유 보기").font(.headline)
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let error = history.readError {
                Text("중지 기록을 읽지 못했습니다. " + error)
            } else if history.records.isEmpty {
                Text("저장한 중지 기록이 없습니다.")
            } else {
                Picker("중지 기록", selection: $selection) {
                    ForEach(history.records) { record in
                        Text(record.date.maaGuiLogFormat + " · " + record.task).tag(Optional(record.id))
                    }
                }
                if let record = history.records.first(where: { $0.id == selection }) ?? history.records.first {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                                GridRow { Text(record.queueAfterFailure == nil ? "중지 요청" : "실패 보고"); Text(record.source) }
                                GridRow { Text(record.queueAfterFailure == nil ? "중지 사유" : "실패 사유"); Text(record.reason) }
                                if let status = record.queueAfterFailure {
                                    GridRow { Text("후속 작업"); Text(status) }
                                }
                                GridRow { Text("마지막 성공 단계"); Text(record.lastStep ?? "기록 없음") }
                                if let recognition = record.recognition {
                                    GridRow { Text("인식 결과"); Text(recognition.metadata.matched.isEmpty ? "일치 없음" : recognition.metadata.matched) }
                                    GridRow { Text("OCR"); Text(recognition.metadata.ocr.isEmpty ? "검출된 텍스트 없음" : recognition.metadata.ocr.joined(separator: " · ")) }
                                }
                            }
                            .textSelection(.enabled)
                            if let jpeg = record.recognition?.jpeg, let image = NSImage(data: jpeg) {
                                Image(nsImage: image)
                                    .resizable().scaledToFit()
                                    .accessibilityLabel("마지막 인식 화면")
                            } else {
                                Text("사용할 수 있는 인식 화면이 없습니다.")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(idealHeight: 390)
                }
            }
        }
        .padding(20)
        .frame(minWidth: 480, idealWidth: 600, maxWidth: 740)
        .frame(maxHeight: 560)
    }
}
