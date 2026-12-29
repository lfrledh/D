import Foundation

/// Only v1 download receipts retain the original signed vocabulary. Do not
/// project these historical statements into current model presentations.
struct ArchivedModelDisclosure: Codable, Equatable, Sendable {
    enum CommercialUse: String, Codable, Sendable { case permittedWithConditions, separateCommercialLicense, nonCommercial, unverified }
    enum LicenseFee: String, Codable, Sendable { case royaltyFreeWithinTerms, additionalLicenseMayRequireFee, notStated }
    struct Component: Codable, Equatable, Sendable {
        let id: String
        let scopes: [String]
        let license: String?
        let summaryKey: String
        let sources: [ModelAcquisitionDisclosure.Source]
    }
    let version: Int
    let checkedAt: String
    let commercialUse: CommercialUse
    let licenseFee: LicenseFee
    let access: ModelAcquisitionDisclosure.Access
    let summaryKey: String
    let components: [Component]
}
