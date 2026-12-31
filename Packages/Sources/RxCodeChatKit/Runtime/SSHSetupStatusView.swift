#if os(macOS)
    import SwiftUI

    struct SSHSetupStatusView: View {
        let host: String
        let progress: SSHSetupProgress
        var result: String?
        let action: () -> Void

        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        private var destination: String {
            if result == nil, let version = progress.localVersion { return "\(host) · \(version)" }
            return host
        }

        var body: some View {
            VStack(spacing: 0) {
                SSHSetupIllustration(connected: result != nil)
                    .padding(.bottom, 26)

                VStack(spacing: 7) {
                    Text(result == nil ? progress.operation.title : "Server connected")
                        .font(.system(size: 26, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                    Label {
                        Text(verbatim: destination).lineLimit(1).truncationMode(.middle)
                    } icon: {
                        Image(systemName: "server.rack")
                    }
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .help(destination)
                }

                if let result {
                    Text(result)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 26)
                    Button("Done", action: action)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    meter.padding(.top, 32)
                    if progress.operation.canCancel {
                        Button(action: action) {
                            Text("Cancel").frame(minWidth: 76)
                        }
                        .buttonStyle(.bordered)
                        .keyboardShortcut(.cancelAction)
                        .disabled(progress.cancelling)
                        .padding(.top, 16)
                    }
                }
            }
            .controlSize(.large)
            .frame(maxWidth: 400)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }

        private var meter: some View {
            let fraction = progress.fraction
            let percent = Int(fraction * 100)
            return VStack(spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(progress.message)
                        .font(.system(size: 14, weight: .medium))
                        .contentTransition(.opacity)
                    Spacer()
                    Text(percent, format: .percent)
                        .font(.system(size: 15, weight: .semibold).monospacedDigit())
                        .contentTransition(.numericText(value: Double(percent)))
                }
                GeometryReader { geometry in
                    Capsule()
                        .fill(.primary.opacity(0.10))
                        .overlay(alignment: .leading) {
                            Capsule()
                                .fill(LinearGradient(colors: [.cyan, .blue], startPoint: .leading, endPoint: .trailing))
                                .frame(width: geometry.size.width * fraction)
                        }
                }
                .frame(height: 7)
                HStack {
                    if !progress.cancelling, let transfer = progress.transfer {
                        Text("\(size(transfer.bytes)) of \(size(transfer.total))")
                        Spacer()
                        if transfer.bytes >= transfer.total {
                            Text("Waiting for server…")
                        } else if let speed = transfer.speed {
                            Text("\(size(speed))/s")
                        }
                    }
                }
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(height: 16)
                // Byte counts can change faster than the meter animation.
                .transaction { $0.animation = nil }
            }
            .frame(maxWidth: 340)
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: fraction)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(progress.message)
            .accessibilityValue(Text(percent, format: .percent))
        }

        private func size(_ bytes: Int) -> String {
            Int64(bytes).formatted(.byteCount(style: .file))
        }
    }

    /// A single moving highlight follows the SSH link. The hardware and lighting
    /// stay static so only the small link needs to redraw during long transfers.
    private struct SSHSetupIllustration: View {
        let connected: Bool
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            ZStack {
                EllipticalGradient(colors: [.indigo.opacity(0.32), .blue.opacity(0.12), .blue.opacity(0)])
                    .frame(width: 510, height: 274)
                link.offset(x: 12, y: -21)
                laptop.offset(x: -99, y: 17)
                server.offset(x: 115, y: 17)
            }
            .frame(width: 360, height: 154)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }

        private var link: some View {
            let arc = Path { path in
                path.move(to: CGPoint(x: 0, y: 96))
                path.addQuadCurve(to: CGPoint(x: 180, y: 96), control: CGPoint(x: 90, y: -80))
            }
            let tint = connected ? Color.green : Color.blue
            return ZStack {
                arc.stroke(tint.opacity(0.68), style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [0.5, 7]))
                if connected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 38, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .green)
                        .background(.green, in: .circle)
                        .offset(y: -40)
                } else if !reduceMotion {
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { time in
                        let phase = (time.date.timeIntervalSinceReferenceDate / 2.2).truncatingRemainder(dividingBy: 1)
                        let trail = arc.trimmedPath(from: max(0, phase - 0.13), to: phase)
                        ZStack {
                            trail.stroke(.cyan, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                                .shadow(color: .blue, radius: 4)
                            if let point = trail.currentPoint {
                                Circle().fill(.white).frame(width: 7, height: 7)
                                    .background(Circle().fill(.cyan).padding(-2))
                                    .shadow(color: .cyan, radius: 6)
                                    .position(point)
                            }
                        }
                    }
                }
            }
            .frame(width: 180, height: 96)
        }

        private var laptop: some View {
            VStack(spacing: -1) {
                ZStack(alignment: .top) {
                    wallpaper
                        .clipShape(.rect(cornerRadius: 5))
                    UnevenRoundedRectangle(bottomLeadingRadius: 2, bottomTrailingRadius: 2)
                        .fill(.black).frame(width: 24, height: 4)
                }
                .frame(width: 128, height: 82)
                .padding(4)
                .background(.black, in: .rect(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.white.opacity(0.65), lineWidth: 1))
                UnevenRoundedRectangle(bottomLeadingRadius: 8, bottomTrailingRadius: 8)
                    .fill(LinearGradient(colors: [.gray, .white, .gray, .white, .gray],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: 162, height: 7)
                    .overlay(alignment: .top) {
                        UnevenRoundedRectangle(bottomLeadingRadius: 4, bottomTrailingRadius: 4)
                            .fill(.black.opacity(0.32)).frame(width: 28, height: 3)
                    }
            }
            .shadow(color: .black.opacity(0.22), radius: 7, y: 7)
        }

        private var wallpaper: some View {
            ZStack {
                LinearGradient(colors: [.indigo, .blue, .cyan], startPoint: .topTrailing, endPoint: .bottomLeading)
                ForEach(0..<3) { index in
                    let offset = CGFloat(index * 15)
                    Path { path in
                        path.move(to: CGPoint(x: -5, y: 80 + offset))
                        path.addCurve(to: CGPoint(x: 136, y: -16 + offset),
                                      control1: CGPoint(x: 52, y: -56 + offset),
                                      control2: CGPoint(x: 76, y: 114 + offset))
                        path.addLine(to: CGPoint(x: 136, y: 94))
                        path.addLine(to: CGPoint(x: -5, y: 94))
                    }
                    .fill(LinearGradient(colors: [.cyan, .blue, .indigo, .purple],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .shadow(color: .indigo.opacity(0.8), radius: 7, y: -3)
                }
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .indigo.opacity(0.6), radius: 3, y: 1)
            }
        }

        private var server: some View {
            VStack(spacing: 3) {
                ForEach(0..<3) { index in
                    HStack(spacing: 5) {
                        Circle()
                            .fill(connected || index == 0 ? Color.green : .cyan)
                            .frame(width: 6, height: 6)
                            .overlay(Circle().strokeBorder(.white.opacity(0.5), lineWidth: 1))
                            .shadow(color: .cyan, radius: 3)
                        Spacer()
                        ForEach(0..<9) { _ in
                            Capsule().fill(.black.opacity(0.5)).frame(width: 2, height: 10)
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(width: 116, height: 30)
                    .background(LinearGradient(colors: [Color(white: 0.98), Color(white: 0.83), Color(white: 0.63)],
                                               startPoint: .top, endPoint: .bottom), in: .rect(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.46), lineWidth: 1))
                    .shadow(color: .black.opacity(0.36), radius: 2, y: 2)
                }
            }
            .background(Color(white: 0.14).padding(.horizontal, 5))
            .shadow(color: .black.opacity(0.22), radius: 7, y: 7)
        }
    }
#endif
