import SwiftUI

struct MainView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        HSplitView {
            SidebarView()
                .frame(minWidth: 318, idealWidth: 338, maxWidth: 390)
            VSplitView {
                DisplayArrangementView()
                    .frame(minHeight: 380, idealHeight: 580, maxHeight: .infinity)
                LogPanelView()
                    .frame(minHeight: 142, idealHeight: 180, maxHeight: 320)
            }
            .frame(minWidth: 690, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 1060, minHeight: 700)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
