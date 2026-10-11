import SwiftUI
import WidgetKit

@main
struct DustjacketWidgetBundle: WidgetBundle {
    var body: some Widget {
        CurrentlyReadingWidget()
        ReadingProgressWidget()
    }
}
