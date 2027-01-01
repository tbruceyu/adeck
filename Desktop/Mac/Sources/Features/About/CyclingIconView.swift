import SwiftUI

/// Shows Adeck's application icon in the About window.
struct CyclingIconView: View {
    var body: some View {
        iconImage
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(height: 128)
            .accessibilityLabel("Adeck Application Icon")
    }

    private var iconImage: Image {
        #if os(macOS)
        if let icon = NSRunningApplication.current.icon {
            return Image(nsImage: icon)
        }
        if let nsImage = NSApp.applicationIconImage {
            return Image(nsImage: nsImage)
        }
        #endif
        return Image("AppIconImage")
    }
}
