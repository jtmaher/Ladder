import SwiftUI
#if os(iOS)
import UIKit

/// Multi-touch on-screen keyboard for playing without a MIDI controller.
/// Where you strike sets the velocity: near the top of a key is soft, near
/// the bottom is loud.
struct TouchKeyboard: View {
    let fifo: MidiEventFIFO

    @State private var octave = 3  // lowest key is C3 (MIDI 48)
    @State private var hold = false
    /// Keys currently held down, as semitones above the lowest key.
    @State private var lit = Set<Int>()

    var body: some View {
        HStack(spacing: 12) {
            controls
            GeometryReader { geo in
                let layout = KeyLayout(size: geo.size)
                ZStack(alignment: .topLeading) {
                    ForEach(0..<KeyLayout.whiteKeyCount, id: \.self) { i in
                        keyShape(layout.whiteFrame(i), isBlack: false,
                                 lit: lit.contains(KeyLayout.whiteOffset(i)))
                    }
                    ForEach(KeyLayout.blackAfter, id: \.self) { i in
                        keyShape(layout.blackFrame(i), isBlack: true,
                                 lit: lit.contains(KeyLayout.whiteOffset(i) + 1))
                    }
                    KeyTouchSurface(baseNote: UInt8(12 * (octave + 1)), fifo: fifo, lit: $lit)
                }
            }
        }
    }

    private func keyShape(_ frame: CGRect, isBlack: Bool, lit: Bool) -> some View {
        let accent = isBlack ? Theme.purple : Theme.cyan
        return RoundedRectangle(cornerRadius: 6)
            .fill(lit ? Theme.magenta.opacity(0.45)
                      : (isBlack ? Theme.bg : Color.white.opacity(0.1)))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(lit ? Theme.magenta : accent.opacity(isBlack ? 0.6 : 0.35),
                            lineWidth: 1)
            )
            .shadow(color: lit ? Theme.magenta.opacity(0.8) : .clear, radius: 8)
            .frame(width: frame.width, height: frame.height)
            .offset(x: frame.minX, y: frame.minY)
    }

    private var controls: some View {
        VStack(spacing: 8) {
            Text("OCT")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .tracking(1.5)
                .foregroundStyle(Theme.textDim)
            HStack(spacing: 6) {
                Button("−") { octave = max(0, octave - 1) }
                    .buttonStyle(NeonButtonStyle())
                Button("+") { octave = min(7, octave + 1) }
                    .buttonStyle(NeonButtonStyle())
            }
            Text("C\(octave)")
                .font(Theme.led(12))
                .foregroundStyle(Theme.green)
                .shadow(color: Theme.green.opacity(0.7), radius: 4)
            Spacer(minLength: 0)
            Button("HOLD") {
                hold.toggle()
                fifo.push(MidiEvent(kind: .controlChange, note: 64, value: hold ? 1 : 0))
            }
            .buttonStyle(NeonButtonStyle(accent: hold ? Theme.magenta : Theme.cyan))
            .shadow(color: hold ? Theme.magenta.opacity(0.8) : .clear, radius: 6)
        }
        .frame(width: 84)
        .padding(.vertical, 6)
    }
}

/// Key geometry, shared by the drawing code and the touch surface.
private struct KeyLayout {
    static let whiteKeyCount = 15  // two octaves plus the top C
    static let whiteSemitones = [0, 2, 4, 5, 7, 9, 11]
    /// White keys (by index) with a black key to their right.
    static let blackAfter = (0..<whiteKeyCount - 1).filter {
        [0, 2, 5, 7, 9].contains(whiteSemitones[$0 % 7])
    }

    let size: CGSize

    private var keyWidth: CGFloat { size.width / CGFloat(Self.whiteKeyCount) }

    /// Semitones above the lowest key for white key `index`.
    static func whiteOffset(_ index: Int) -> Int {
        12 * (index / 7) + whiteSemitones[index % 7]
    }

    func whiteFrame(_ index: Int) -> CGRect {
        CGRect(x: CGFloat(index) * keyWidth, y: 0, width: keyWidth - 3, height: size.height)
    }

    func blackFrame(_ index: Int) -> CGRect {
        let width = keyWidth * 0.62
        return CGRect(x: CGFloat(index + 1) * keyWidth - width / 2 - 1.5, y: 0,
                      width: width, height: size.height * 0.6)
    }

    /// The key under `point` and how far down it was struck (0 top, 1 bottom).
    func key(at point: CGPoint) -> (offset: Int, depth: CGFloat)? {
        guard size.width > 0, size.height > 0 else { return nil }
        for i in Self.blackAfter {
            let frame = blackFrame(i)
            if frame.contains(point) {
                return (Self.whiteOffset(i) + 1, point.y / frame.height)
            }
        }
        let index = min(max(Int(point.x / keyWidth), 0), Self.whiteKeyCount - 1)
        return (Self.whiteOffset(index), min(max(point.y / size.height, 0), 1))
    }
}

/// Invisible layer over the keys that turns raw touches into notes. It uses
/// UIKit touch handling rather than SwiftUI gestures because a SwiftUI gesture
/// holds back a lone stationary finger for over half a second.
private struct KeyTouchSurface: UIViewRepresentable {
    let baseNote: UInt8
    let fifo: MidiEventFIFO
    @Binding var lit: Set<Int>

    func makeUIView(context: Context) -> KeyTouchView {
        let view = KeyTouchView()
        view.isMultipleTouchEnabled = true
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: KeyTouchView, context: Context) {
        view.baseNote = baseNote
        view.fifo = fifo
        view.onLitChange = { lit = $0 }
    }

    static func dismantleUIView(_ view: KeyTouchView, coordinator: ()) {
        view.releaseAll()
    }
}

private final class KeyTouchView: UIView {
    var baseNote: UInt8 = 48
    var fifo: MidiEventFIFO?
    var onLitChange: ((Set<Int>) -> Void)?

    /// What each finger is holding. The note is stored, not recomputed, so
    /// changing octave while holding a key still releases the right note.
    private var held: [UITouch: (offset: Int, note: UInt8)] = [:]

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let layout = KeyLayout(size: bounds.size)
        for touch in touches {
            guard let key = layout.key(at: touch.location(in: self)) else { continue }
            let note = UInt8(clamping: Int(baseNote) + key.offset)
            if !held.values.contains(where: { $0.note == note }) {
                fifo?.push(MidiEvent(kind: .noteOn, note: note,
                                     value: Float(0.35 + 0.65 * key.depth)))
            }
            held[touch] = (key.offset, note)
        }
        onLitChange?(Set(held.values.map(\.offset)))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        release(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        release(touches)
    }

    func releaseAll() {
        release(Set(held.keys))
    }

    private func release(_ touches: Set<UITouch>) {
        for touch in touches {
            guard let key = held.removeValue(forKey: touch) else { continue }
            // Two fingers on one key: the note ends when the last one lifts.
            if !held.values.contains(where: { $0.note == key.note }) {
                fifo?.push(MidiEvent(kind: .noteOff, note: key.note))
            }
        }
        onLitChange?(Set(held.values.map(\.offset)))
    }
}
#endif

/// Lays out its content at natural size, then scales it uniformly to fill the
/// available space (up to 1.3x, so large screens get bigger touch targets).
struct FitToSpace<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var natural = CGSize.zero

    var body: some View {
        GeometryReader { geo in
            let scale = natural.width > 0 && natural.height > 0
                ? min(1.3, geo.size.width / natural.width, geo.size.height / natural.height)
                : 1
            content
                .fixedSize()
                .onGeometryChange(for: CGSize.self) { $0.size } action: { natural = $0 }
                .scaleEffect(scale)
                .frame(width: geo.size.width, height: geo.size.height)
        }
    }
}
