import SwiftUI

/// What the page in the browser looks like, and what there is to do on it. It is drawn, so it is right for every browser and in the dark, and leaves
/// out what nobody has to look at.
struct PagePicture: View {
    enum Kind: Hashable {
        /// Chrome, and nearly everything that is built on it: the switch is at the top right.
        case chromium(address: String)
        /// The switch is at the bottom left, and only the upper part of the page takes the folder. Anywhere else, Edge opens a list of files.
        case edge
        /// One of its settings first, unless Mozilla has signed the add-on.
        case firefox(isSigned: Bool)
    }
    private enum Moment: CaseIterable { case begin, reach, on, lift, carry, added }

    let kind: Kind
    /// With the numbers of the steps that are below it.
    var isNumbered = false
    @State private var moment = Moment.carry

    private var hasSwitch: Bool { kind != .firefox(isSigned: true) }

    var body: some View {
        scene(moment)
        .modifier(Played(moments: hasSwitch ? Moment.allCases : [.begin, .lift, .carry, .added], still: .carry, moment: $moment) { moment in
            switch moment {
            case .begin: (.easeInOut(duration: 0.4), 1.2)
            case .reach: (.easeInOut(duration: 0.8), 0.95)
            case .on: (.easeInOut(duration: 0.18), 0.9)
            case .lift: (.easeInOut(duration: 0.5), 0.75)
            case .carry: (.easeInOut(duration: 1), 1.45)
            case .added: (.easeOut(duration: 0.3), 2.4)
            }
        })
        .frame(width: Self.size.width, height: Self.size.height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        // The steps say the same in words.
        .accessibilityHidden(true)
    }

    static let size = CGSize(width: 452, height: 196)
    private static let page = CGRect(x: 26, y: 16, width: 400, height: 164)

    // MARK: - Places

    private var switchPlace: CGPoint { switch kind { case .chromium: CGPoint(x: 405, y: 53); case .edge: CGPoint(x: 124, y: 166); case .firefox: CGPoint(x: 405, y: 81) } }
    private var dropPlace: CGPoint { switch kind { case .chromium: CGPoint(x: 226, y: 128); case .edge: CGPoint(x: 283, y: 88); case .firefox: CGPoint(x: 226, y: hasSwitch ? 134 : 112) } }
    /// Where the window with the steps is.
    private let hand = CGPoint(x: 398, y: 178)

    private func scene(_ now: Moment) -> some View {
        let isOn = !hasSwitch || ![.begin, .reach].contains(now), isCarried = now == .lift || now == .carry
        let folder = now == .carry || now == .added ? dropPlace : hand, pointer = now == .begin ? CGPoint(x: 250, y: 150) : now == .reach || now == .on ? switchPlace : folder
        return ZStack {
            Palette.sky
            frame
            content(isOn: isOn, isOver: now == .carry, isAdded: now == .added)
            Image(nsImage: carried).resizable().frame(width: 40, height: 40)
                .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                .scaleEffect(now == .added ? 0.3 : 1).opacity(isCarried ? 1 : 0).position(folder)
            if isNumbered {
                if hasSwitch { number(1).position(x: kind == .edge ? 14 : kind == .firefox(isSigned: false) ? 424 : 298, y: switchPlace.y) }
                number(hasSwitch ? 2 : 1).opacity(now == .added ? 0 : 1).position(x: dropPlace.x - 38, y: dropPlace.y - 12)
            }
            Image(systemName: "cursorarrow").font(.system(size: 17, weight: .medium)).foregroundStyle(.white, .black).shadow(color: .black, radius: 0.6).shadow(color: .black.opacity(0.5), radius: 1.5, y: 1)
                .position(x: pointer.x + 7, y: pointer.y + 9).opacity(now == .added ? 0 : 1)
        }
    }

    private var carried: NSImage { if case .firefox = kind { NSWorkspace.shared.icon(forFile: Browsers.addOn.path) } else { NSWorkspace.shared.icon(for: .folder) } }

    // MARK: - The page

    private var paper: Color { Palette.paper }
    private var line: Color { .primary.opacity(0.12) }

    /// A window that could be that of any browser.
    private var frame: some View {
        let p = Self.page
        return ZStack {
            RoundedRectangle(cornerRadius: 9, style: .continuous).fill(paper).shadow(color: .black.opacity(0.16), radius: 7, y: 3)
            VStack(spacing: 0) {
                ZStack {
                    UnevenRoundedRectangle(topLeadingRadius: 9, topTrailingRadius: 9, style: .continuous).fill(.primary.opacity(0.07))
                    HStack(spacing: 5) { ForEach(0..<3, id: \.self) { _ in Circle().fill(.primary.opacity(0.18)).frame(width: 7, height: 7) }; Spacer() }.padding(.leading, 11)
                    Text(address).font(.system(size: 9)).foregroundStyle(.secondary).frame(width: 190, height: 14).background(paper, in: Capsule())
                }
                .frame(height: 24)
                Spacer(minLength: 0)
            }
        }
        .frame(width: p.width, height: p.height).position(x: p.midX, y: p.midY)
    }
    private var address: String { switch kind { case .chromium(let a): a; case .edge: "edge://extensions"; case .firefox: hasSwitch ? "about:config" : "Any page" } }

    @ViewBuilder private func content(isOn: Bool, isOver: Bool, isAdded: Bool) -> some View {
        switch kind {
        case .chromium:
            label("Extensions", 11, .semibold).position(x: 68, y: 53)
            toggle(isOn, "Developer mode").position(x: 361, y: 53)
            buttons(3).opacity(isOn ? 1 : 0).position(x: 130, y: 75)
            Rectangle().fill(line).frame(width: 400, height: 0.5).position(x: 226, y: 88)
            if isOver {
                UnevenRoundedRectangle(bottomLeadingRadius: 9, bottomTrailingRadius: 9, style: .continuous).fill(Palette.water.opacity(0.14)).frame(width: 400, height: 92).position(x: 226, y: 134)
                label("Drop to install", 9).position(x: 226, y: 165)
            }
            card.opacity(isAdded ? 1 : 0).scaleEffect(isAdded ? 1 : 0.92).position(dropPlace)
        case .edge:
            UnevenRoundedRectangle(bottomLeadingRadius: 9, style: .continuous).fill(.primary.opacity(0.04)).frame(width: 116, height: 140).position(x: 84, y: 110)
            Image(systemName: "line.3.horizontal").font(.system(size: 9, weight: .semibold)).position(x: 41, y: 56)
            label("Extensions", 11, .semibold).position(x: 82, y: 56)
            ForEach(0..<2, id: \.self) { n in Capsule().fill(line).frame(width: n == 0 ? 78 : 60, height: 5).position(x: n == 0 ? 77 : 68, y: 78 + CGFloat(n) * 14) }
            label("Developer mode", 8).position(x: 68, y: 166)
            knob(isOn).position(switchPlace)
            label("Developer options", 7.5, .semibold).opacity(isOn ? 1 : 0).position(x: 190, y: 60)
            buttons(2).opacity(isOn ? 1 : 0).position(x: 336, y: 60)
            RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(line).frame(width: 258, height: 34).position(x: 285, y: 92)
            if isOver { drop(CGRect(x: 149, y: 46, width: 270, height: 74)) }
            card.opacity(isAdded ? 1 : 0).scaleEffect(isAdded ? 1 : 0.92).position(x: 283, y: 92)
        case .firefox:
            if hasSwitch {
                Text("xpinstall.signatures.required").font(.system(size: 9)).foregroundStyle(.secondary).padding(.horizontal, 8).frame(width: 372, height: 16, alignment: .leading).background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4)).position(x: 226, y: 56)
                label("xpinstall.signatures.required", 9, .semibold).position(x: 112, y: 81)
                Text(isOn ? "false" : "true").font(.system(size: 9, weight: isOn ? .bold : .regular)).contentTransition(.identity).position(x: 330, y: 81)
                Image(systemName: "arrow.left.arrow.right").font(.system(size: 9)).foregroundStyle(Palette.waterText).position(switchPlace)
                Rectangle().fill(line).frame(width: 372, height: 0.5).position(x: 226, y: 94)
            }
            if isOver { drop(hasSwitch ? CGRect(x: 40, y: 100, width: 372, height: 70) : CGRect(x: 40, y: 54, width: 372, height: 114)) }
            HStack(spacing: 8) {
                Mark(size: 20)
                label("Add Downpour?", 9, .semibold)
                Text("Add").font(.system(size: 9, weight: .semibold)).foregroundStyle(.white).padding(.horizontal, 10).padding(.vertical, 3).background(Palette.deep, in: RoundedRectangle(cornerRadius: 4))
            }
            .padding(9).background(paper, in: RoundedRectangle(cornerRadius: 7)).overlay { RoundedRectangle(cornerRadius: 7).stroke(line) }.shadow(color: .black.opacity(0.15), radius: 5, y: 2)
            .opacity(isAdded ? 1 : 0).position(dropPlace)
        }
    }

    // MARK: - What it is made of

    private func label(_ text: String, _ size: CGFloat, _ weight: Font.Weight = .regular) -> some View { Text(text).font(.system(size: size, weight: weight)).fixedSize() }
    private func knob(_ isOn: Bool) -> some View {
        Capsule().fill(isOn ? AnyShapeStyle(Palette.water) : AnyShapeStyle(.primary.opacity(0.22))).frame(width: 22, height: 13)
            .overlay(alignment: isOn ? .trailing : .leading) { Circle().fill(.white).padding(2) }
    }
    private func toggle(_ isOn: Bool, _ text: String) -> some View { HStack(spacing: 7) { label(text, 9); knob(isOn) }.fixedSize().frame(width: 110, alignment: .trailing) }
    private func buttons(_ count: Int) -> some View {
        HStack(spacing: 6) { ForEach(["Load unpacked", "Pack extension", "Update"].prefix(count), id: \.self) { label($0, 7.5).padding(.horizontal, 8).padding(.vertical, 3).overlay { Capsule().strokeBorder(Palette.water.opacity(0.6), lineWidth: 0.8) } } }.fixedSize()
    }
    private func drop(_ area: CGRect) -> some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Palette.water.opacity(0.14)).frame(width: area.width, height: area.height).position(x: area.midX, y: area.midY)
    }
    private var card: some View {
        HStack(spacing: 9) {
            Mark(size: 28)
            VStack(alignment: .leading, spacing: 3) { label("Downpour", 10, .semibold); Capsule().fill(line).frame(width: 74, height: 4) }
            Image(systemName: "checkmark.circle.fill").font(.system(size: 15)).foregroundStyle(Palette.water)
        }
        .padding(.horizontal, 11).padding(.vertical, 8).background(paper, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(line) }.shadow(color: .black.opacity(0.12), radius: 4, y: 2)
    }
}

/// Shows one moment after the other, and that a few times. Somebody may leave the window open for hours, so then it rests at the one that says
/// the most. It does so from the start if that is what somebody wants, or if there is little power.
private struct Played<Moment: Equatable>: ViewModifier {
    let moments: [Moment], still: Moment
    @Binding var moment: Moment
    /// How it gets to a moment, and how long it is before the next one.
    let pace: (Moment) -> (Animation, Double)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.task(id: reduceMotion) {
            guard !reduceMotion, !Snapshots.isRunning, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return moment = still }
            for _ in 0..<10 {
                for next in moments {
                    let (animation, time) = pace(next)
                    withAnimation(animation) { moment = next }
                    do { try await Task.sleep(for: .seconds(time)) } catch { return }
                }
            }
            withAnimation(.easeInOut(duration: 0.6)) { moment = still }
        }
    }
}

/// Downpour's sign, as browsers show it, and with the margin that apps have around theirs. The one for the Dock is so large that the window would take
/// a tenth of a second longer to open.
struct Mark: View {
    let size: CGFloat
    private static let picture = Bundle.main.url(forResource: "128", withExtension: "png", subdirectory: "Extension/icons").flatMap(NSImage.init(contentsOf:)) ?? NSApp.applicationIconImage ?? NSImage()
    var body: some View { Image(nsImage: Self.picture).resizable().interpolation(.high).padding(size * 0.09).frame(width: size, height: size) }
}

/// The number of a step, in the picture and next to the words.
struct StepNumber: View {
    let n: Int
    var body: some View { Text("\(n)").font(.system(size: 12, weight: .bold)).foregroundStyle(.white).frame(width: 21, height: 21).background(Palette.deep, in: Circle()) }
}
private func number(_ n: Int) -> some View { StepNumber(n: n).overlay { Circle().stroke(.white, lineWidth: 1.5) }.shadow(color: .black.opacity(0.25), radius: 2, y: 1) }

/// Drops on their way from the browser to Downpour.
struct ConnectedPicture: View {
    let browser: NSImage
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isAtRest = Snapshots.isRunning || ProcessInfo.processInfo.isLowPowerModeEnabled

    var body: some View {
        HStack(spacing: 18) {
            Image(nsImage: browser).resizable().frame(width: 60, height: 60)
            drops.frame(width: 96, height: 24)
            Mark(size: 60).overlay(alignment: .bottomTrailing) { CheckMark(size: 21).offset(x: 5, y: 4) }
        }
        .frame(width: PagePicture.size.width, height: 124)
        .background(Palette.sky, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityHidden(true)
        .task { try? await Task.sleep(for: .seconds(40)); isAtRest = true }
    }

    private var drops: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: isAtRest || reduceMotion)) { t in row(isAtRest || reduceMotion ? 0.3 : t.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6) }
    }
    private func row(_ phase: Double) -> some View {
        Canvas { c, size in
            for n in 0..<4 {
                let at = (Double(n) + phase) / 4, x = at * size.width, edge = min(1, min(at, 1 - at) * 5)
                c.fill(Path(roundedRect: CGRect(x: x - 7, y: size.height / 2 - 2.5, width: 14, height: 5), cornerRadius: 2.5), with: .color(Palette.water.opacity(edge)))
            }
        }
    }
}

/// A click on a download, and Downpour's window.
struct TryPicture: View {
    /// The browser, if that has kept the file for itself.
    var keeper: NSImage?
    private enum Moment: CaseIterable { case begin, reach, press, open }
    @State private var moment = Moment.open

    var body: some View {
        scene(moment)
        .modifier(Played(moments: keeper == nil ? Moment.allCases : [], still: .open, moment: $moment) { moment in
            switch moment {
            case .begin: (.easeInOut(duration: 0.4), 1)
            case .reach: (.easeInOut(duration: 0.8), 0.95)
            case .press: (.easeInOut(duration: 0.12), 0.2)
            case .open: (.spring(duration: 0.45), 2.8)
            }
        })
        .frame(width: PagePicture.size.width, height: 150)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityHidden(true)
    }

    private func scene(_ now: Moment) -> some View {
        let isOpen = now == .open, paper = Palette.paper
        return ZStack {
            Palette.sky
            VStack(alignment: .leading, spacing: 9) {
                Capsule().fill(.primary.opacity(0.55)).frame(width: 128, height: 8)
                VStack(alignment: .leading, spacing: 5) { Capsule().frame(width: 176, height: 5); Capsule().frame(width: 140, height: 5) }.foregroundStyle(.primary.opacity(0.14))
                Text("Download the wallpaper").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.white).padding(.horizontal, 11).padding(.vertical, 6).background(Palette.deep, in: RoundedRectangle(cornerRadius: 6)).scaleEffect(now == .press ? 0.94 : 1)
                Spacer(minLength: 0)
            }
            .padding(18).frame(width: 236, height: 122, alignment: .topLeading)
            .background(paper, in: RoundedRectangle(cornerRadius: 9, style: .continuous)).shadow(color: .black.opacity(0.14), radius: 6, y: 3).position(x: 148, y: 78)
            HStack(spacing: 10) {
                if let keeper { Image(nsImage: keeper).resizable().frame(width: 34, height: 34) } else { Mark(size: 34) }
                VStack(alignment: .leading, spacing: 6) { Text("Downpour wallpaper").font(.system(size: 10, weight: .semibold)); Capsule().fill(keeper == nil ? AnyShapeStyle(Palette.water) : AnyShapeStyle(.primary.opacity(0.25))).frame(width: 104, height: 5) }
            }
            .padding(12).background(paper, in: RoundedRectangle(cornerRadius: 10, style: .continuous)).shadow(color: .black.opacity(0.22), radius: 9, y: 4)
            .scaleEffect(isOpen ? 1 : 0.6).opacity(isOpen ? 1 : 0).position(x: 330, y: 88)
            Image(systemName: "cursorarrow").font(.system(size: 17, weight: .medium)).foregroundStyle(.white, .black).shadow(color: .black, radius: 0.6).shadow(color: .black.opacity(0.5), radius: 1.5, y: 1)
                .position(now == .begin ? CGPoint(x: 236, y: 128) : CGPoint(x: 142, y: 104))
        }
    }
}

/// The button in the corner of a video.
struct VideoPicture: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous).fill(LinearGradient(colors: [Color(nsColor: NSColor(hex: 0x1B4A5A)), Color(nsColor: NSColor(hex: 0x0C1A21))], startPoint: .top, endPoint: .bottom)).frame(width: 56, height: 34)
            .overlay { Image(systemName: "play.fill").font(.system(size: 9)).foregroundStyle(.white.opacity(0.5)).offset(x: -8, y: 4) }
            .overlay(alignment: .topTrailing) { Image(systemName: "arrow.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.white).frame(width: 20, height: 12).background(Palette.water, in: RoundedRectangle(cornerRadius: 3)).padding(3) }
    }
}
