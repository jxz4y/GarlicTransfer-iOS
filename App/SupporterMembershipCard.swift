import SwiftUI
import GarlicCore

struct SupporterMembershipCard:View {
    @Environment(\.garlicScreenPalette) private var palette
    @AppStorage("privacyMode") private var privacyMode=false
    let membership:SupporterMembership
    let accent:Color
    let dashboard:URL
    let preview:Bool
    var username:String?=nil
    private var now:Date {Date()}
    private var isActive:Bool {membership.active(at:now)}
    private var isExpired:Bool {membership.expired(at:now)}
    private var planLabel:String {
        switch membership.plan {case .monthly:return "Monthly supporter";case .oneTime:return "One-time supporter";case .unknown:return "Supporter"}
    }
    private var dateLabel:String {
        if isExpired{return "Expired"}
        return "Current access ends"
    }
    var body:some View {
        VStack(spacing:13) {
            Image(systemName:"heart.fill").font(.system(size:34,weight:.semibold)).foregroundStyle(accent).accessibilityHidden(true)
            Text("Thank you for supporting GarlicSaves!").garlicFont(.headline,weight:.bold).multilineTextAlignment(.center).fixedSize(horizontal:false,vertical:true)
            if preview {
                Label("Supporter preview · sample data",systemImage:"eye").garlicFont(.caption,weight:.medium).foregroundStyle(.secondary)
            }
            if let username,!preview,!privacyMode {Text(username).garlicFont(.subheadline,weight:.medium).foregroundStyle(.secondary)}
            HStack(spacing:6){
                Image(systemName:isExpired ? "clock.badge.exclamationmark" : (isActive ? "checkmark.seal.fill" : "questionmark.circle")).accessibilityHidden(true)
                Text(LocalizedStringKey(isExpired ? "Priority expired" : (isActive ? "Priority active" : "Status unavailable")))
            }.garlicFont(.subheadline,weight:.semibold).foregroundStyle(isExpired ? Color.orange : accent)
            Text(LocalizedStringKey(planLabel)).garlicFont(.subheadline).foregroundStyle(.secondary)
            if let days=membership.daysRemaining(at:now) {
                Group { if days==0 {Text("0 days")} else if days==1 {Text("\(days) day")} else {Text("\(days) days")} }
                    .font(.system(size:34,weight:.bold,design:.rounded)).monospacedDigit()
                    .padding(.top,3)
                Text(LocalizedStringKey(isExpired ? "Access has ended" : "Remaining in current period")).garlicFont(.caption).foregroundStyle(.secondary)
                if let fraction=membership.remainingFraction(at:now) {
                    ProgressView(value:fraction).tint(accent).accessibilityLabel("Current membership time remaining")
                }
            }
            Divider().padding(.vertical,2)
            if let date=membership.expiresAt {
                LabeledContent(LocalizedStringKey(dateLabel)){Text(date,format:.dateTime.month(.abbreviated).day().year()).font(.subheadline.monospacedDigit())}
            }
            if !isExpired,membership.automaticRenewal==true,let renewal=membership.nextRenewal {
                LabeledContent("Scheduled renewal"){Text(renewal,format:.dateTime.month(.abbreviated).day().year()).font(.subheadline.monospacedDigit())}
            }
            if membership.plan == .monthly || (membership.plan == .unknown && membership.automaticRenewal != nil) {
                LabeledContent("Automatic renewal") {
                    Label(LocalizedStringKey(membership.renewalLabel),systemImage:membership.automaticRenewal==true ? "checkmark.circle.fill" : (membership.automaticRenewal==false ? "xmark.circle" : "questionmark.circle"))
                        .foregroundStyle(membership.automaticRenewal==true ? Color.green : .secondary)
                }.garlicFont(.subheadline)
            }
            HStack(alignment:.top,spacing:8) {
                Image(systemName:"info.circle").foregroundStyle(accent).garlicFont(.caption)
                    .accessibilityHidden(true)
                Text(LocalizedStringKey(renewalNote)).garlicFont(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true)
            }.frame(maxWidth:.infinity,alignment:.leading)
                .padding(12).background(accent.opacity(0.08),in:RoundedRectangle(cornerRadius:10))
            Divider().padding(.vertical,2)
            VStack(alignment:.leading,spacing:12) {
                Text(LocalizedStringKey(isExpired ? "Supporter benefits" : "Your priority benefits")).garlicFont(.subheadline,weight:.semibold)
                benefit("Priority queue",symbol:"bolt.fill")
                benefit("Faster decryption & encryption",symbol:"timer")
                benefit("Service capacity and limits may vary.",symbol:"infinity")
            }.frame(maxWidth:.infinity,alignment:.leading)
            if membership.plan == .oneTime || membership.automaticRenewal==false || isExpired {
                Link(destination:URL(string:"https://garlicsaves.com/donate/priority")!) {
                    Text("Renew support").garlicFont(.subheadline,weight:.semibold).frame(maxWidth:.infinity).frame(minHeight:32)
                }.buttonStyle(.borderedProminent).tint(palette.button ?? accent).controlSize(.small).buttonBorderShape(.roundedRectangle(radius:10)).disabled(preview)
            }
            Link(destination:dashboard) {
                Label("GarlicSaves dashboard",systemImage:"arrow.up.right").garlicFont(.subheadline,weight:.medium).frame(maxWidth:.infinity)
            }.buttonStyle(.bordered).tint(palette.button ?? accent).buttonBorderShape(.roundedRectangle(radius:10))
        }.frame(maxWidth:.infinity).padding(.vertical,12)
    }
    private var renewalNote:String {
        if isExpired{return "Renew your support on GarlicSaves if you wish to continue priority access."}
        if membership.plan == .oneTime{return "This plan does not renew automatically. Renew manually to continue priority access."}
        switch membership.automaticRenewal {
        case true?:return "Your plan renews automatically. Manage billing on GarlicSaves."
        case false?:return "Automatic renewal is off. Access continues until the end of the current paid period."
        case nil:return "Automatic renewal has not been verified. Check your billing provider for the current status."
        }
    }
    private func benefit(_ label:String,symbol:String)->some View {
        HStack(spacing:10){
            Image(systemName:symbol).foregroundStyle(isExpired ? Color.secondary : accent).frame(width:24).accessibilityHidden(true)
            Text(LocalizedStringKey(label)).garlicFont(.subheadline)
        }.accessibilityElement(children:.combine)
    }
}
