import DownpourCore
import SwiftUI

struct QueueSettings: View {
    @Bindable var center: DownloadCenter
    @State private var id = Queue.main

    private var queue: Binding<Queue> {
        Binding { center.settings.queue(id) } set: { new in center.settings.change(queue: id) { $0 = new } }
    }

    var body: some View {
        let q = queue
        Form {
            Section {
                Picker("Queue", selection: $id) { ForEach(center.settings.queues) { Text($0.name).tag($0.id) } }
                HStack {
                    Button("New queue") {
                        let new = Queue(name: "Queue \(center.settings.queues.count + 1)")
                        center.settings.queues.append(new)
                        id = new.id
                    }
                    if id != Queue.main {
                        Button("Delete this queue") { let old = id; id = Queue.main; center.settings.queues.removeAll { $0.id == old } }
                            .help("What is waiting in it moves to the main queue")
                    }
                }
                if id != Queue.main { TextField("Name", text: q.name) }
            }
            Section {
                Stepper("Downloads at the same time: \(q.wrappedValue.maxActive)", value: q.maxActive, in: 1...20)
                Stepper(q.wrappedValue.retries == 0 ? "Don’t try failed downloads again" : "Try failed downloads again: \(q.wrappedValue.retries) times", value: q.retries, in: 0...50)
            }
            Section {
                Toggle("Run on a schedule", isOn: q.schedule.isOn)
                if q.wrappedValue.schedule.isOn {
                    DatePicker("Start at", selection: time(q.schedule.start), displayedComponents: .hourAndMinute)
                    Toggle("Stop at a set time", isOn: Binding { q.wrappedValue.schedule.stop != nil } set: { q.wrappedValue.schedule.stop = $0 ? 7 * 60 : nil })
                    if q.wrappedValue.schedule.stop != nil {
                        DatePicker("Stop at", selection: time(Binding { q.wrappedValue.schedule.stop ?? 0 } set: { q.wrappedValue.schedule.stop = $0 }), displayedComponents: .hourAndMinute)
                    }
                    Picker("Run", selection: q.schedule.every) {
                        Text("once a day").tag(Int?.none)
                        ForEach([15, 30, 60, 120, 240, 480], id: \.self) { m in Text(m < 60 ? "every \(m) minutes" : m == 60 ? "every hour" : "every \(m / 60) hours").tag(Int?.some(m)) }
                    }
                    LabeledContent("Days") { days(q.schedule.days) }
                }
            } footer: {
                let schedule = q.wrappedValue.schedule, stops = schedule.isOn && schedule.stop != nil
                Text("“Download later” puts a download in the queue. A queue runs while this Mac is awake and Downpour is open." + (center.settings.staysAwake ? " If downloads are waiting and the Mac is plugged in, Downpour keeps it awake for the 12 hours before the start." : "")
                    + (stops ? " Some servers only send files from the beginning. Those are finished even after the stop time." : "")).modifier(Footnote())
            }
            Section {
                Toggle("Keep its files up to date", isOn: q.keepsUpToDate)
            } footer: {
                Text("Every run also looks for newer versions of the files it has already downloaded, and replaces the old ones.").modifier(Footnote())
            }
            Section {
                WhenDonePicker(title: "When everything is done", selection: q.after, opens: "Open a file or app")
                if q.wrappedValue.after == .open {
                    LabeledContent(q.wrappedValue.opens.map { ($0 as NSString).lastPathComponent } ?? "Nothing chosen") {
                        Button("Choose…") { let p = NSOpenPanel(); if p.runModal() == .OK, let u = p.url { q.wrappedValue.opens = u.path } }
                    }
                }
            }
        }
    }

    private func days(_ days: Binding<Set<Int>>) -> some View {
        HStack(spacing: 4) {
            ForEach(1...7, id: \.self) { day in
                Toggle(Calendar.current.veryShortWeekdaySymbols[day - 1], isOn: Binding { days.wrappedValue.contains(day) } set: { if $0 { days.wrappedValue.insert(day) } else { days.wrappedValue.remove(day) } })
                    .toggleStyle(.button).accessibilityLabel(Calendar.current.weekdaySymbols[day - 1])
            }
        }
    }

    private func time(_ minutes: Binding<Int>) -> Binding<Date> {
        Binding { Calendar.current.date(bySettingHour: minutes.wrappedValue / 60, minute: minutes.wrappedValue % 60, second: 0, of: Date()) ?? Date() } set: {
            let c = Calendar.current.dateComponents([.hour, .minute], from: $0)
            minutes.wrappedValue = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        }
    }
}

struct WhenDonePicker: View {
    let title: String
    @Binding var selection: WhenDone
    let opens: String
    @State private var isRefused = false

    var body: some View {
        Picker(title, selection: Binding { selection } set: { new in
            guard new == .shutDown else { selection = new; return }
            // Only offer what macOS will allow when the time comes.
            Power.askToShutDown { ok in if ok { selection = .shutDown } else { isRefused = true } }
        }) {
            Text("Do nothing").tag(WhenDone.nothing)
            Text(opens).tag(WhenDone.open)
            Text("Quit Downpour").tag(WhenDone.quit)
            Text("Put this Mac to sleep").tag(WhenDone.sleep)
            Text("Shut this Mac down").tag(WhenDone.shutDown)
        }
        .alert("Downpour isn’t allowed to shut this Mac down", isPresented: $isRefused) {} message: {
            Text("You can change that in System Settings, under Privacy & Security > Automation.")
        }
    }
}
