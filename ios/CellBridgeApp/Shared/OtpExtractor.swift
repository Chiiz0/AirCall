import Foundation

/// Extracts 4–8 digit verification codes (OTP) from Chinese & English carrier, banking, and login SMS texts.
public enum OtpExtractor {

    private static let patterns: [String] = [
        // Keyword followed closely by 4-8 digits (e.g. "验证码：849201", "校验码为 123456", "OTP is 492019")
        #"(?i)(?:验证码|校验码|动态码|确认码|激活码|登录码|verification\s*code|security\s*code|passcode|code|otp)[^\d]{0,12}(?<!\d)(\d{4,8})(?!\d)"#,
        // 4-8 digits followed closely by keyword (e.g. "849201 是您的登录验证码", "739102 is your verification code")
        #"(?i)(?<!\d)(\d{4,8})(?!\d)[^\n]{0,14}(?:是您的|为您的|验证码|校验码|动态码|is\s+your[\s\w]{0,18}code)"#
    ]

    public static func extract(from body: String) -> String? {
        guard !body.isEmpty else { return nil }
        let nsRange = NSRange(body.startIndex..<body.endIndex, in: body)

        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
                continue
            }
            if let match = regex.firstMatch(in: body, options: [], range: nsRange),
               match.numberOfRanges > 1,
               let codeRange = Range(match.range(at: 1), in: body) {
                return String(body[codeRange])
            }
        }
        return nil
    }
}
