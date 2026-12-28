import ActivityKit
import SwiftUI
import WidgetKit

@main
struct UploadActivityBundle: WidgetBundle {
  var body: some Widget { UploadActivityWidget() }
}

/// The phone design of the app (lib/design) as a Live Activity: the parcel card
/// fills up, the percent is the hero.
struct UploadActivityWidget: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: UploadActivityAttributes.self) { context in
      LockScreenCard(card: Card(context))
        .activityBackgroundTint(Look.ink)
        .activitySystemActionForegroundColor(.white)
    } dynamicIsland: { context in
      let card = Card(context)
      return DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          Parcel(card: card, size: 52).padding(.leading, 6).padding(.top, 4)
        }
        DynamicIslandExpandedRegion(.center) {
          CardText(card: card).frame(maxWidth: .infinity, alignment: .leading)
        }
        DynamicIslandExpandedRegion(.trailing) {
          Hero(card: card, size: 26).padding(.trailing, 6).padding(.top, 8)
        }
        DynamicIslandExpandedRegion(.bottom) {
          // Inset, or the island's round corners cut the ends off.
          if card.running {
            Bar(fraction: card.state.fraction)
              .padding(.horizontal, 12).padding(.top, 4).padding(.bottom, 8)
          }
        }
      } compactLeading: {
        Image(card.sticker).resizable().scaledToFit().frame(width: 25, height: 25)
      } compactTrailing: {
        switch card.phase {
        case .preparing: Ring(fraction: 0)
        case .done: Image("sticker-check").resizable().scaledToFit().frame(width: 23, height: 23)
        case .paused, .failed: Image(systemName: "pause.fill").foregroundStyle(Look.warn)
        default:
          Text("\(card.state.percent)%")
            .font(Look.title(14)).monospacedDigit().foregroundStyle(.white)
        }
      } minimal: {
        if card.running {
          Ring(fraction: card.state.fraction)
        } else {
          Image(card.sticker).resizable().scaledToFit().frame(width: 23, height: 23)
        }
      }
      .keylineTint(Look.main)
    }
  }
}

/// `Look` in lib/design/design.dart. Keep the values the same.
private enum Look {
  static let main = Color(red: 0x8B / 255, green: 0x6C / 255, blue: 1)
  static let deep = Color(red: 0x38 / 255, green: 0x2B / 255, blue: 0x66 / 255)
  static let second = Color(red: 0x2F / 255, green: 0xE6 / 255, blue: 0xA0 / 255)
  static let third = Color(red: 1, green: 0x5F / 255, blue: 0xA8 / 255)
  static let ink = Color(red: 0x0C / 255, green: 0x0B / 255, blue: 0x0F / 255)
  static let dim = Color(red: 0xB5 / 255, green: 0xB1 / 255, blue: 0xC0 / 255)
  static let warn = Color(red: 1, green: 0xD8 / 255, blue: 0x4D / 255)

  // The names inside ArchivoExpanded-Heavy.ttf and Onest-SemiBold.ttf. Every
  // Onest file has the same one, so this target can hold only one of them.
  static func title(_ size: CGFloat) -> Font { .custom("Archivo-SemiBold", size: size) }
  static func text(_ size: CGFloat) -> Font { .custom("Onest-Regular", size: size) }
}

/// The state, and what it says in words.
private struct Card {
  let state: UploadActivityAttributes.ContentState
  let phase: UploadActivityAttributes.ContentState.Phase

  init(_ context: ActivityViewContext<UploadActivityAttributes>) {
    state = context.state
    // Odin stopped sending news: it was closed.
    phase = context.isStale && Self.isRunning(context.state.phase) ? .paused : context.state.phase
  }

  private static func isRunning(_ phase: UploadActivityAttributes.ContentState.Phase) -> Bool {
    switch phase {
    case .preparing, .sending, .waiting, .finishing: return true
    case .done, .paused, .failed: return false
    }
  }

  var running: Bool { Self.isRunning(phase) }
  var stopped: Bool { phase == .paused || phase == .failed }

  var headline: String {
    switch phase {
    case .preparing: return "Getting your files ready…"
    case .sending: return state.left ?? "Uploading…"
    case .waiting: return "Waiting for the network…"
    case .finishing: return "Finishing up…"
    case .done: return "Your link is ready"
    case .paused: return "Paused at \(state.percent)%"
    case .failed: return "This didn’t send"
    }
  }

  var detail: String? {
    switch phase {
    case .done: return "Tap to share it"
    case .paused: return "Open Odin to keep sending"
    case .failed: return "Open Odin to see why"
    default: return state.detail
    }
  }

  var sticker: String {
    switch state.kind {
    case "photo", "film", "doc": return "sticker-\(state.kind)"
    default: return "sticker-box"
    }
  }

  var scene: String {
    switch state.kind {
    case "photo", "film", "doc": return "scene-\(state.kind)"
    default: return "scene-many"
    }
  }
}

private struct LockScreenCard: View {
  let card: Card

  var body: some View {
    VStack(spacing: 14) {
      HStack(spacing: 18) {
        Parcel(card: card, size: 66)
        CardText(card: card).frame(maxWidth: .infinity, alignment: .leading)
        Hero(card: card, size: 36)
      }
      if card.running { Bar(fraction: card.state.fraction) }
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 18)
    .background {
      ZStack {
        glow(Look.main, .topLeading, 0.42)
        glow(Look.second, .trailing, 0.2)
        glow(Look.third, .bottom, 0.2)
      }
    }
    .dynamicTypeSize(...DynamicTypeSize.xLarge)
    .accessibilityElement(children: .combine)
  }

  private func glow(_ color: Color, _ center: UnitPoint, _ opacity: Double) -> some View {
    RadialGradient(
      colors: [color.opacity(opacity), color.opacity(0)], center: center,
      startRadius: 0, endRadius: 190)
  }
}

private struct CardText: View {
  let card: Card

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(card.state.name)
        .font(Look.title(16)).foregroundStyle(.white)
        .lineLimit(1).truncationMode(.middle).minimumScaleFactor(0.75)
      Text(card.headline)
        .font(Look.text(14)).foregroundStyle(card.stopped ? Look.warn : .white)
        .lineLimit(1).minimumScaleFactor(0.8)
      if let detail = card.detail {
        Text(detail)
          .font(Look.text(12.5)).foregroundStyle(Look.dim)
          .lineLimit(1).minimumScaleFactor(0.8)
      }
    }
  }
}

/// The percent, or a sticker once it is over.
private struct Hero: View {
  let card: Card
  let size: CGFloat

  var body: some View {
    if card.running {
      if card.state.total > 0 {
        (Text("\(card.state.percent)").font(Look.title(size))
          + Text("%").font(Look.title(size * 0.5)))
          .monospacedDigit().foregroundStyle(.white)
          .lineLimit(1).fixedSize()
          .contentTransition(.numericText())
      }
    } else if card.phase == .done {
      Image("sticker-check").resizable().scaledToFit()
        .frame(width: size * 1.3, height: size * 1.3)
        .rotationEffect(.degrees(8))
        .accessibilityHidden(true)
    }
  }
}

/// `ParcelCard`: a thick white border, a picture, and the liquid rising.
private struct Parcel: View {
  let card: Card
  let size: CGFloat

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
    ZStack {
      LinearGradient(colors: [Look.main, Look.deep], startPoint: .topLeading, endPoint: .bottomTrailing)
      Image(card.scene).resizable().scaledToFill()
      if card.phase != .done {
        Liquid(level: card.state.fraction).fill(Look.main.opacity(0.78))
      }
    }
    .frame(width: size, height: size)
    .grayscale(card.stopped ? 1 : 0)
    .clipShape(shape)
    .overlay(shape.strokeBorder(card.stopped ? Look.dim : .white, lineWidth: size < 60 ? 2.5 : 3))
    .overlay(alignment: .topTrailing) {
      sticker("sticker-star", 0.32, angle: 8).offset(x: size * 0.13, y: -size * 0.1)
    }
    .overlay(alignment: .bottomLeading) {
      sticker("sticker-heart", 0.36, angle: -13).offset(x: -size * 0.15, y: size * 0.04)
    }
    .accessibilityHidden(true)
  }

  private func sticker(_ name: String, _ scale: CGFloat, angle: Double) -> some View {
    Image(name).resizable().scaledToFit()
      .frame(width: size * scale, height: size * scale)
      .rotationEffect(.degrees(angle))
  }
}

private struct Liquid: Shape {
  var level: Double

  var animatableData: Double {
    get { level }
    set { level = newValue }
  }

  func path(in rect: CGRect) -> Path {
    var path = Path()
    guard level > 0, rect.width > 0, rect.height > 0 else { return path }
    let top = rect.height * (1 - level)
    let wave = level >= 1 ? 0 : rect.height * 0.03
    path.move(to: CGPoint(x: 0, y: rect.height))
    for x in stride(from: 0, through: rect.width, by: 2) {
      path.addLine(to: CGPoint(x: x, y: top + sin(x / rect.width * 4 * .pi) * wave))
    }
    path.addLine(to: CGPoint(x: rect.width, y: rect.height))
    path.closeSubpath()
    return path
  }
}

private struct Bar: View {
  let fraction: Double

  var body: some View {
    GeometryReader { box in
      Capsule().fill(.white.opacity(0.14))
      // The whole gradient, uncovered from the left as the upload goes on.
      LinearGradient(
        colors: [Look.main, Look.third, Look.second], startPoint: .leading, endPoint: .trailing
      )
      .mask(alignment: .leading) {
        Capsule().frame(width: fraction > 0 ? max(9, box.size.width * fraction) : 0)
      }
    }
    .frame(height: 9)
    .accessibilityHidden(true)
  }
}

private struct Ring: View {
  let fraction: Double

  var body: some View {
    ZStack {
      Circle().stroke(.white.opacity(0.2), lineWidth: 3.5)
      Circle().trim(from: 0, to: fraction)
        .stroke(Look.main, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
        .rotationEffect(.degrees(-90))
    }
    .frame(width: 18, height: 18)
    .padding(2)
    .accessibilityLabel("\(Int(fraction * 100))%")
  }
}
