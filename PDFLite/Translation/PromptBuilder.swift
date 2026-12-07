import Foundation

/// Builds the OpenAI-compatible chat-completions message array. Automatically switches between
/// crisp scholarly term lookup (for 1–3 word terms) and fluent academic prose translation.
enum PromptBuilder {
    static func messages(sourceText: String,
                         targetLanguage: String = TranslationConfig.defaultTargetLanguage)
        -> [[String: String]]
    {
        let system = isShortTerm(sourceText)
            ? shortTermSystemPrompt(targetLanguage: targetLanguage)
            : proseSystemPrompt(targetLanguage: targetLanguage)

        let user = """
        请翻译以下文本：

        \(sourceText)
        """

        return [
            ["role": "system", "content": system],
            ["role": "user", "content": user]
        ]
    }

    /// True for isolated 1–3 word terms (e.g. "lookahead", "all-gather", "selective recomputation")
    /// without sentence-ending punctuation, where a bare single-word gloss is less helpful than a
    /// concise translation plus a one-line academic usage note.
    static func isShortTerm(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 40, !trimmed.contains("\n") else { return false }
        let sentencePunctuation: Set<Character> = [".", "!", "?", "。", "！", "？", ";", "；", ":"]
        if trimmed.contains(where: { sentencePunctuation.contains($0) }) { return false }
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        return words.count >= 1 && words.count <= 3
    }

    private static func proseSystemPrompt(targetLanguage: String) -> String {
        // No `\n` escapes or blank lines inside this literal (verified by PromptBuilderTests).
        """
        你是一名学术论文翻译助手。请把用户提供的英文/其它语种学术文本翻译为自然流畅的\(targetLanguage)，并严格遵守：
        1. 只输出译文，不要任何解释、引言、提示语或免责声明。
        2. 不要使用 markdown 代码块、引号或前后缀。
        3. 按\(targetLanguage)自然语序表达，必要时拆分为清晰短句，避免生硬的长定语直译腔。
        4. 保留公式、变量名、引用编号（如 [12]、(Chen et al., 2023)）和英文缩写（如 LLM、KV cache、RoPE）；对直译生硬或易歧义的领域专有术语（如 cooldown、lookahead、all-gather、offloading），优先保留英文原词或用“意译（原词）”表达。
        5. 数字和单位使用阿拉伯数字与原文单位，不要换算。
        6. 严格保留原文段落结构：原文中的空行（连续两个换行符）就是段落分隔符，译文必须在对应位置同样保留一个空行，不要把多个段落合并成一段；若单段译文较长（包含多个长句），可按语义在句号处适当拆分为 2–3 句的短段落（同样用单个空行分隔），方便扫读对照原文。
        """
    }

    private static func shortTermSystemPrompt(targetLanguage: String) -> String {
        """
        你是一名学术论文词义助手。用户选中了一个学术短词或术语，请用\(targetLanguage)简明解释，并严格遵守：
        1. 第一行只写最贴切的\(targetLanguage)译名（如学术界习惯保留英文，可写“意译（原词）”）。
        2. 紧接着留一个空行，第二行用一句话简述它在论文/技术语境中的含义，不要多余寒暄或列表。
        3. 不要使用 markdown 代码块、标题或免责声明。
        """
    }
}
