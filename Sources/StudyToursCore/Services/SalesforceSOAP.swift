import Foundation

/// The few Salesforce calls that exist only in the SOAP API (partner WSDL) — lead conversion.
public enum SalesforceSOAP {

    public struct ConvertResult: Equatable, Sendable {
        public var success: Bool
        public var contactId: String?
        public var accountId: String?
        public var errors: [String]
    }

    static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    /// `convertLead` for one lead without an opportunity: into an existing account (or, without one, a new account
    /// Salesforce creates from the lead's company) and, if given, an existing contact.
    public static func convertLeadEnvelope(sessionId: String, leadId: String, accountId: String?, contactId: String?,
                                           convertedStatus: String) -> String {
        // element order follows the LeadConvert type in the partner WSDL
        var fields = ""
        if let a = accountId { fields += "<urn:accountId>\(xmlEscape(a))</urn:accountId>" }
        if let c = contactId { fields += "<urn:contactId>\(xmlEscape(c))</urn:contactId>" }
        fields += "<urn:convertedStatus>\(xmlEscape(convertedStatus))</urn:convertedStatus>"
        fields += "<urn:doNotCreateOpportunity>true</urn:doNotCreateOpportunity>"
        fields += "<urn:leadId>\(xmlEscape(leadId))</urn:leadId>"
        fields += "<urn:overwriteLeadSource>false</urn:overwriteLeadSource>"
        fields += "<urn:sendNotificationEmail>false</urn:sendNotificationEmail>"
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <soapenv:Envelope xmlns:soapenv="http://schemas.xmlsoap.org/soap/envelope/" xmlns:urn="urn:partner.soap.sforce.com">
        <soapenv:Header><urn:SessionHeader><urn:sessionId>\(xmlEscape(sessionId))</urn:sessionId></urn:SessionHeader></soapenv:Header>
        <soapenv:Body><urn:convertLead><urn:leadConverts>\(fields)</urn:leadConverts></urn:convertLead></soapenv:Body>
        </soapenv:Envelope>
        """
    }

    /// Reads the `convertLead` response (or a SOAP fault).
    public static func parseConvertResult(_ xml: String) -> ConvertResult {
        func values(_ tag: String, in s: String) -> [String] {
            let pattern = "<(?:[A-Za-z0-9]+:)?\(tag)(?:\\s[^>]*)?>([\\s\\S]*?)</(?:[A-Za-z0-9]+:)?\(tag)>"
            return s.matches(of: try! Regex(pattern)).compactMap { m in m.output[1].substring.map(String.init) }
        }
        if let fault = values("faultstring", in: xml).first {
            return ConvertResult(success: false, contactId: nil, accountId: nil, errors: [fault])
        }
        let result = values("result", in: xml).first ?? ""
        let errors = values("errors", in: result).compactMap { values("message", in: $0).first }
        let nonEmpty: (String) -> String? = { v in v.isEmpty ? nil : v }
        return ConvertResult(success: values("success", in: result).first == "true",
                             contactId: values("contactId", in: result).first.flatMap(nonEmpty),
                             accountId: values("accountId", in: result).first.flatMap(nonEmpty),
                             errors: errors)
    }
}
