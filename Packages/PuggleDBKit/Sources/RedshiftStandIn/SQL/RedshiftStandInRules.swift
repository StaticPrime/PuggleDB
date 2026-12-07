import Foundation

/// One behavior of Redshift's that the stand-in's SQL layer plays, with the AWS documentation page it follows and, for a
/// refusal, Redshift's SQLSTATE and words. The rewriter takes every text it sends a client from here, so a live round
/// against real Redshift corrects this table and nothing else.
struct RedshiftStandInRule: Sendable, Hashable {
    /// The rule's ID in statement events: "transaction.truncate-commits".
    let id: String
    /// The AWS pages it follows, as paths under https://docs.aws.amazon.com/redshift/latest/ ("dg/r_TRUNCATE.html").
    let sources: [String]
    /// What the stand-in does, in a sentence.
    let summary: String
    /// For a refusal: the SQLSTATE.
    let code: String?
    /// For a refusal or a notice: the words, with `{name}` placeholders the statement fills in.
    let message: String?
    /// Whether `message` is the AWS page's own text. When false it's PostgreSQL 8.0's wording or the stand-in's own,
    /// for a live round to confirm.
    let isDocumentedText: Bool
    /// Whether the rule refuses what Redshift does and the stand-in can't play, in the stand-in's own sentence.
    let isGap: Bool

    init(_ id: String, sources: [String], summary: String, code: String? = nil, message: String? = nil, isDocumentedText: Bool = false,
         isGap: Bool = false) {
        self.id = id
        self.sources = sources
        self.summary = summary
        self.code = code
        self.message = message
        self.isDocumentedText = isDocumentedText
        self.isGap = isGap
    }

    /// `message` with each `{name}` replaced by its value.
    func message(_ values: [String: String] = [:]) -> String {
        var text = message ?? ""
        for (name, value) in values {
            text = text.replacingOccurrences(of: "{\(name)}", with: value)
        }
        return text
    }

    /// A refusal by this rule, in its words, pointing at `position` (1-based, in characters of the client's text).
    func refusal(_ values: [String: String] = [:], position: Int? = nil, detail: String? = nil, hint: String? = nil,
                 notices: [RedshiftStandInNotice] = [], logText: String) -> RedshiftStandInRefusal {
        RedshiftStandInRefusal(code: code ?? RedshiftStandInRules.gapCode, message: message(values), detail: detail, hint: hint, position: position,
                               notices: notices, isGap: isGap, rule: id, logText: logText)
    }
}

/// The stand-in's rule table: every rewrite and refusal of the SQL layer, by area.
enum RedshiftStandInRules {
    /// The SQLSTATE of the stand-in's own refusals: what Redshift does and the stand-in can't play.
    static let gapCode = "0A000"

    /// Every rule, in the order the areas are listed.
    static let table: [RedshiftStandInRule] = transactionRules + commandRules + settingRules + functionRules + syntaxRules + systemRules
        + opsRules
        + loadRules
        + sharingRules
        + showRules
        + tableRules
        + alterTableRules
        + schemaRules
        + viewRules
        + accessRules
        + maintenanceRules

    /// A rule by its ID.
    static let byID: [String: RedshiftStandInRule] = Dictionary(table.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

    /// The stand-in's own sentence for what Redshift does and it can't play.
    static func gapSentence(_ what: String) -> String {
        "The local Redshift stand-in doesn't support \(what)."
    }

    /// A refusal in the stand-in's own sentence: "The local Redshift stand-in doesn't support …".
    static func gap(_ what: String, rule: RedshiftStandInRule, position: Int? = nil, logText: String) -> RedshiftStandInRefusal {
        RedshiftStandInRefusal(code: gapCode, message: gapSentence(what), position: position, isGap: true, rule: rule.id, logText: logText)
    }
}
