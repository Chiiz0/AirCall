import Foundation

/// Extracts 4–8 digit verification codes (OTP) from Chinese & English carrier, banking, and login SMS texts
/// while rejecting common non-OTP numeric fields (`zipcode`, `postcode`, `unicode`, `error code`).
public enum OtpExtractor {

    private static let patterns: [String] = [
        // 1. Chinese OTP keywords followed closely by 4-8 digits (e.g. "验证码：849201", "授权码为 123456", "短信口令 9021")
        #"(?:验证码|校验码|动态码|确认码|激活码|登录码|随机码|安全码|授权码|认证码|短信口令)[^\d\n]{0,12}(?<!\d)(\d{4,8})(?!\d)"#,
        // 2. English OTP keywords with word boundaries & negative lookbehind against error/zip/post/area/status codes
        #"(?i)(?<!error\s)(?<!status\s)(?<!area\s)(?<!zip\s)(?<!post\s)\b(?:verification\s*code|security\s*code|login\s*code|auth(?:entication)?\s*code|one[-\s]?time\s*code|passcode|otp|code)\b[^\d\n]{0,12}(?<!\d)(\d{4,8})(?!\d)"#,
        // 3. 4-8 digits (including "G-582910") followed closely by Chinese or English OTP keywords
        #"(?i)(?<!\d)(\d{4,8})(?!\d)[^\n]{0,16}(?:是您的|为您的|验证码|校验码|动态码|随机码|安全码|授权码|is\s+your[\s\w-]{0,22}\b(?:code|otp|passcode)\b)"#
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
