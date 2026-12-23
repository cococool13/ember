import SwiftUI

struct ClockField: View {
    var title: String
    var symbol: String
    @Binding var time: ClockTime

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol)
                .font(Theme.body(12)).foregroundStyle(Theme.ash)
                .frame(height: 16)
            DatePicker(title, selection: date, displayedComponents: .hourAndMinute)
                .labelsHidden().datePickerStyle(.field).controlSize(.regular)
                .accessibilityLabel(title)
                .fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var date: Binding<Date> {
        Binding(
            get: { Calendar.current.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: Date()) ?? Date() },
            set: {
                let c = Calendar.current.dateComponents([.hour, .minute], from: $0)
                time = ClockTime(hour: c.hour ?? 0, minute: c.minute ?? 0)
            }
        )
    }
}
