import SwiftUI
import LenticularCore
import LenticularKit

struct WelcomeView: View {
    @Binding var showImporter: Bool
    @State private var appear = false

    var body: some View {
        VStack(spacing: 6) {
            Spacer(minLength: 10)
            FloatingStack(count: 6)
                .frame(width: 420, height: 330)
                .scaleEffect(appear ? 1 : 0.85)
                .opacity(appear ? 1 : 0)
            Text("Lenticular")
                .font(.system(size: 46, weight: .bold, design: .rounded))
                .foregroundStyle(LinearGradient(colors: [.white, Color(red: 0.95, green: 0.85, blue: 1)], startPoint: .top, endPoint: .bottom))
                .opacity(appear ? 1 : 0)
                .offset(y: appear ? 0 : 12)
            Text("Drop a burst of handheld RAW frames.\nGet one image with more detail than your sensor has.")
                .font(.title3)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.bottom, 18)
                .opacity(appear ? 1 : 0)
            Button { showImporter = true } label: { Label("Choose RAW Files…", systemImage: "plus.square.on.square") }
                .buttonStyle(GlowButtonStyle())
                .keyboardShortcut("o", modifiers: .command)
                .opacity(appear ? 1 : 0)
            HStack(spacing: 22) {
                Hint(icon: "camera.aperture", text: "Canon CR3 · CR2 and most other RAW formats")
                Hint(icon: "hand.raised", text: "8–20 frames, shot by hand, no tripod")
                Hint(icon: "square.and.arrow.down.on.square", text: "DNG and TIFF for DxO, Lightroom, Capture One")
            }
            .padding(.top, 26)
            .opacity(appear ? 1 : 0)
            Spacer(minLength: 10)
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { withAnimation(.spring(response: 0.9, dampingFraction: 0.8)) { appear = true } }
    }
}

struct Hint: View {
    var icon: String
    var text: String
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(Theme.teal)
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: 230, alignment: .leading)
    }
}
