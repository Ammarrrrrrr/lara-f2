//
//  ConsoleView.swift
//  lara
//
//  Embedded developer console: live log stream, connection status and a
//  command bar wired to the same TCConsole command registry (and JS layer)
//  the outbound socket uses.
//

import SwiftUI
import Combine

/// Bridges the Objective-C TCConsole callbacks into SwiftUI-observable state.
final class ConsoleModel: ObservableObject {
    @Published var logs: [String] = []
    @Published var statusText: String = "Disconnected"
    @Published var statusColor: Color = .red
    @Published var host: String
    @Published var port: String

    init() {
        let console = TCConsole.shared
        host = console.host
        port = String(console.port)

        console.onLog = { [weak self] line in
            guard let self else { return }
            self.append(line)
        }
        console.onStatus = { [weak self] status, detail in
            guard let self else { return }
            switch status {
            case .connected:
                self.statusText = "Connected \(detail)"
                self.statusColor = .green
            case .connecting:
                self.statusText = "Connecting \(detail)"
                self.statusColor = .orange
            case .error:
                self.statusText = "Error: \(detail)"
                self.statusColor = .red
            default:
                self.statusText = "Disconnected"
                self.statusColor = .red
            }
            self.append("[status] \(self.statusText)")
        }
    }

    private func append(_ line: String) {
        DispatchQueue.main.async {
            self.logs.append(line)
            if self.logs.count > 400 {
                self.logs.removeFirst(self.logs.count - 400)
            }
        }
    }

    func start() {
        TCConsole.shared.start()
    }

    func applyConnection() {
        let console = TCConsole.shared
        console.host = host
        if let value = UInt16(port) { console.port = value }
        console.stop()
        console.start()
    }

    func send(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        var name = text
        var args: [String: Any] = [:]
        if let space = text.firstIndex(of: " ") {
            name = String(text[..<space])
            let jsonPart = String(text[text.index(after: space)...])
                .trimmingCharacters(in: .whitespaces)
            if !jsonPart.isEmpty,
               let data = jsonPart.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                args = object
            }
        }

        append("> \(text)")
        TCConsole.shared.executeLocalCommand(name, args: args.isEmpty ? nil : args) { result, error in
            if let error = error {
                self.append("error: \(error.localizedDescription)")
            } else {
                self.append("=> \(Self.pretty(result))")
            }
        }
    }

    static func pretty(_ value: Any?) -> String {
        guard let value else { return "ok" }
        if let string = value as? String { return string }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value,
                                                  options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return "\(value)"
    }
}

struct DeveloperConsoleView: View {
    @ObservedObject var model: ConsoleModel
    @Environment(\.dismiss) private var dismiss
    @State private var commandText = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                connectionBar
                Divider()
                logList
                Divider()
                commandBar
            }
            .navigationTitle("Developer Console")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { model.send("help") } label: {
                        Image(systemName: "questionmark.circle")
                    }
                }
            }
        }
    }

    private var connectionBar: some View {
        VStack(spacing: 8) {
            HStack {
                Circle().fill(model.statusColor).frame(width: 10, height: 10)
                Text(model.statusText).font(.caption).lineLimit(1)
                Spacer()
            }
            HStack {
                TextField("Host", text: $model.host)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.decimalPad)
                    .autocorrectionDisabled()
                TextField("Port", text: $model.port)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numberPad)
                    .frame(width: 70)
                Button("Apply") { model.applyConnection() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
    }

    private var logList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(model.logs.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(.system(.caption2, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(index)
                    }
                }
                .padding(8)
            }
            .onChange(of: model.logs.count) { count in
                if count > 0 { proxy.scrollTo(count - 1, anchor: .bottom) }
            }
        }
    }

    private var commandBar: some View {
        HStack {
            TextField("command, e.g. state   |   js.eval {\"script\":\"1+1\"}",
                      text: $commandText)
                .textFieldStyle(.roundedBorder)
                .font(.system(.caption, design: .monospaced))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit(submit)
            Button("Send", action: submit)
                .buttonStyle(.borderedProminent)
        }
        .padding(8)
    }

    private func submit() {
        let text = commandText
        commandText = ""
        model.send(text)
    }
}
