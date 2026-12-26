import Foundation
import QuillframeWorkspace

struct DocumentTemplate: Identifiable, Sendable {
    enum Content: Sendable {
        case text(filename: String, source: String)
        case cucSlides
    }

    let id: String
    let name: String
    let detail: String
    let content: Content

    private init(id: String, name: String, detail: String, content: Content) {
        self.id = id
        self.name = name
        self.detail = detail
        self.content = content
    }

    private init(id: String, name: String, detail: String, filename: String, source: String) {
        self.init(id: id, name: name, detail: detail, content: .text(filename: filename, source: source))
    }

    private static let chineseTypesetting = """
        #set page(paper: "a4", margin: (x: 26mm, y: 24mm), numbering: "1")
        #set text(
          lang: "zh", region: "cn", size: 11pt,
          font: ((name: "CMU Serif", covers: "latin-in-cjk"), "Songti SC"),
        )
        """

    static let defaultForNewDocument = DocumentTemplate(
        id: "chinese", name: "中文文档（默认）", detail: "中文宋体 · English in CMU Serif", filename: "untitled.typ",
        source: """
        // 中文文档模板：中文使用宋体，英文使用 CMU Serif。
        #set document(title: "中文文档标题")
        \(chineseTypesetting)
        #set par(justify: true, first-line-indent: 2em, leading: 0.8em)
        #set heading(numbering: "1.")

        #align(center)[
          #text(size: 24pt, weight: "bold")[中文文档标题]
          #v(6pt)
          作者姓名 · #datetime.today().display("[year] 年 [month] 月 [day] 日")
        ]

        = 引言
        在这里介绍写作背景，说明本文想回答的问题。

        = 正文
        在这里展开主要内容。可以混排中文与英文，例如 “English text in CMU Serif”。

        = 总结
        在这里归纳要点，并写下你的结论。
        """ + "\n"
    )

    static let notesOrganizer = DocumentTemplate(
        id: "notes-organizer", name: "笔记整理", detail: "自动生成目录与页码 · 适合课程、阅读和试验记录", filename: "notes-organizer.typ",
        source: """
        // 到下面的「开始写笔记」处写正文。每条笔记以 = 标题 开头，目录和编号由 Typst 生成。
        #let notebook-title = "笔记整理"
        #let ink = rgb("#203537")
        #let pine = rgb("#28685D")
        #let muted = rgb("#546967")
        #let mist = rgb("#EFF5F2")
        #let rule = rgb("#D1DFD7")
        #let entries = heading.where(level: 1, outlined: true)
        #set document(title: notebook-title)
        #set page(
          paper: "a4", margin: (x: 24mm, y: 21mm), numbering: "1",
          footer: context [
            #line(length: 100%, stroke: 0.55pt + rule)
            #text(size: 8.5pt, fill: muted)[#notebook-title #h(1fr) #counter(page).display()]
          ],
        )
        #set text(
          lang: "zh", region: "cn", size: 11pt, fill: ink,
          font: ((name: "CMU Serif", covers: "latin-in-cjk"), "Songti SC"),
        )
        #set par(leading: 0.68em)
        #set heading(numbering: "1.1")
        #set terms(hanging-indent: 0pt, separator: [: #h(0.35em)], spacing: 6pt)
        #show heading.where(level: 1): set text(size: 17pt, fill: ink, weight: "bold")
        #show heading.where(level: 1): set block(above: 18pt, below: 9pt)
        #show heading.where(level: 2): set text(size: 12pt, fill: pine, weight: "bold")
        #show outline.entry: set text(size: 10pt, fill: pine)

        #let summary(body) = block(
          width: 100%, fill: mist, stroke: (left: 2pt + pine), inset: (x: 11pt, y: 8pt),
        )[#text(fill: pine, weight: "bold")[小结] #h(0.55em) #body]

        #block(width: 100%, fill: ink, inset: (x: 17pt, y: 14pt), radius: 6pt)[
          #text(size: 9pt, tracking: 0.13em, fill: rgb("#B8DBD0"))[NOTEBOOK]
          #v(4pt)
          #text(size: 28pt, weight: "bold", fill: white)[#notebook-title]
          #v(5pt)
          #text(size: 10pt, fill: rgb("#D9E8E1"))[阅读 · 课程 · 实践 #h(1fr) #context [#query(entries).len() 条笔记]]
        ]
        #context if query(entries).len() > 0 [
          #block(width: 100%, fill: mist, inset: (x: 13pt, y: 9pt), radius: 5pt)[
            #text(size: 10pt, weight: "bold", fill: pine)[目录]
            #outline(title: none, target: entries)
          ]
        ]

        // ── 开始写笔记 ──
        // 用 = 写笔记标题；可用 == 分节。小结和 / 标签: 内容 都是可选的。
        = 阅读：把摘录写成自己的话
        #summary[先合上原文复述，再核对摘录。能解释清楚的内容，才算真的理解了。]

        / 来源: 学习方法阅读摘记。
        / 关键点: 除了原句和出处，也记下它回答的问题，并补一个自己的例子。
        / 下一步: 明天不看原文，试着复述一个概念。

        = 试验：让旧笔记更容易查找
        #summary[试着给每条笔记一个能直接回答「我在找什么？」的标题。]

        / 想法与尝试: 先给三条旧笔记换上具体标题，保留原来的内容做对照。
        / 结果与证据: 记下查找同一条信息时用的关键词和耗时。
        / 原因与教训: 分开记录已验证的原因，以及下次还要排除的猜测。
        / 下一步: 用这次的结果决定哪种写法值得保留。
        """ + "\n"
    )

    static let cucSlides = DocumentTemplate(
        id: "cuc-slides", name: "中国传媒大学幻灯片",
        detail: "从 GitHub 下载原版主题和素材", content: .cucSlides
    )

    static let blank = DocumentTemplate(
        id: "blank", name: "Blank document", detail: "Start with a clean page", filename: "untitled.typ", source: ""
    )

    static let article = DocumentTemplate(
        id: "article", name: "Basic Article", detail: "An essay or short paper", filename: "article.typ",
        source: """
        #set page(paper: "a4", margin: 26mm, numbering: "1")
        #set text(font: "CMU Serif", size: 11pt)
        #set par(justify: true, leading: 0.72em)
        #set heading(numbering: "1.")

        #align(center)[
          #text(size: 25pt, weight: "bold")[A title worth reading]
          #v(5pt)
          Your name · #datetime.today().display("[month repr:long] [year]")
        ]
        #v(1em)

        = Abstract
        In one paragraph, describe your question, method, and conclusion.

        = Introduction
        Begin with the problem you want to solve and why it matters.

        = Conclusion
        Summarize what the reader should take away.
        """ + "\n"
    )

    static let notes = DocumentTemplate(
        id: "notes", name: "Math notes", detail: "Definitions, proofs, and equations", filename: "math-notes.typ",
        source: """
        #set page(paper: "a4", margin: 25mm, numbering: "1")
        #set text(font: "CMU Serif", size: 12pt)
        #set heading(numbering: "1.")
        #let accent = rgb("#167d6a")
        #let definition(body) = block(
          fill: rgb("#edf7f3"), stroke: (left: 3pt + accent), inset: 12pt, width: 100%,
          [*Definition.* #body],
        )

        #text(size: 29pt, weight: "bold", fill: accent)[Math notes]

        = Limits
        #definition[We write $lim_(x -> a) f(x) = L$ if the values of $f$ approach $L$ as $x$ approaches $a$.]

        == A familiar example
        $ lim_(x -> 0) sin(x) / x = 1 $

        = Exercises
        + Compute $lim_(x -> 2) (x^2 - 4) / (x - 2)$.
        + Give an example of a function without a limit at zero.
        """ + "\n"
    )

    static let studio = DocumentTemplate(
        id: "studio", name: "Advanced Mathematics", detail: "A sample mathematics notebook", filename: "advanced_math.typ",
        source: """
        // Advanced Mathematics · a typeset notebook
        #import math: cases, frac, lim
        #set document(title: "Advanced Mathematics")
        #set text(font: ("Libertinus Serif", "Songti SC"), size: 12pt)
        #set par(leading: 0.73em)
        #set heading(numbering: "1.1")
        #set math.equation(numbering: none)

        // ------ Notebook palette ------
        #let ink = rgb("#23232d")
        #let violet = rgb("#8055c4")
        #let teal = rgb("#009187")
        #let rose = rgb("#d74383")
        #let blue = rgb("#317ac7")
        #let gray = rgb("#aaa8ab")
        #let porcelain = rgb("#f8f7f4")
        #let slate = rgb("#2b2b2b")
        #let cover-top = gradient.linear(violet.darken(12%), rose, angle: 0deg)
        #let cover-bottom = gradient.linear(teal.lighten(22%), blue, angle: 0deg)

        // ------ Page and heading styles ------
        #set page(
          width: 184mm, height: 230mm,
          margin: (x: 23mm, y: 15mm),
          fill: porcelain, numbering: "1",
        )
        #set text(fill: ink)
        #show heading.where(level: 1): set text(fill: violet, size: 19pt)
        #show heading.where(level: 2): set text(fill: teal, size: 13pt)
        #show heading.where(level: 2): set block(above: 1.1em, below: 0.55em)

        // ------ Definitions and examples ------
        #let definition(body) = block(
          width: 100%, inset: 10pt,
          radius: 3pt, fill: rgb("#e8f2ee"),
          stroke: (left: 2pt + teal),
          body,
        )
        #let example(body) = block(
          width: 100%, inset: (x: 10pt, y: 8pt),
          fill: rgb("#ede9f5"), body,
        )

        // ------ Cover artwork ------
        #let waves = box(width: 76pt, height: 76pt, radius: 38pt, fill: rgb("#41484c"))[
          #align(center + horizon)[
            #text(size: 31pt, fill: rgb("#ccb5bd"))[$integral$]
          ]
        ]
        #page(
          width: 184mm, height: 230mm,
          margin: (x: 22mm, y: 21mm), fill: slate,
          background: [
            #place(top + left, rect(width: 100%, height: 27mm, fill: cover-top))
            #place(bottom + left, rect(width: 100%, height: 19mm, fill: cover-bottom))
          ],
        )[
          #set text(fill: gray)
          #align(center)[
            #v(17mm)
            #waves
            #v(3pt)
            #text(size: 9pt, fill: gray.darken(12%))[Notes on analysis]
            #v(23pt)
            #text(size: 25pt, weight: "bold", fill: violet)[Advanced Mathematics]
            #v(12pt)
            #line(length: 76%, stroke: 1.5pt + rose.darken(14%))
            #v(10pt)
            #text(size: 16pt, weight: "bold")[高等数学课堂笔记]
            #v(8pt)
            #text(size: 10pt)[§1 函数与极限   §2 数列极限   §3 函数的极限]
            #v(23pt)
            #text(size: 10pt, fill: teal.lighten(27%))[Definitions · Examples · Practice]
            #v(31pt)
            #text(size: 9pt, fill: gray.darken(16%))[An introductory notebook on mathematical analysis]
          ]
        ]

        = 函数与极限
        == 预备知识
        A function assigns each input exactly one output. Its domain matters as much as its rule.
        == 映射
        For $f: A -> B$, the image of $a$ is written $f(a)$.

        = 数列极限
        == 定义
        #definition[We write $lim_(n -> infinity) a_n = L$ when all sufficiently late terms lie arbitrarily close to $L$.]
        == 性质
        The limit of a convergent sequence is unique.
        == 极限存在准则
        A bounded monotone sequence converges.
        == Summary
        #example[The sequence $a_n = 1/n$ converges to zero.]

        = 函数的极限
        == 函数极限的定义
        The value $lim_(x -> a) f(x)$ describes nearby inputs, not necessarily the value at $a$.
        == 无穷极限
        $ lim_(x -> 0^+) 1/x = infinity $
        == 函数极限性质
        Sums and products preserve limits when both individual limits are finite.
        """ + "\n"
    )

    static let welcomeTemplates: [DocumentTemplate] = [defaultForNewDocument, notesOrganizer, cucSlides, .blank, .article, .notes]
    static let all = welcomeTemplates + [.studio]

    static func customTemplates(_ saved: [SavedTemplate]) -> [DocumentTemplate] {
        var names = Set(welcomeTemplates.map(\.name))
        return saved.map { template in
            var name = template.filename
            var index = 2
            while !names.insert(name).inserted {
                name = "\(template.filename) (\(index))"
                index += 1
            }
            // Suggest a fresh name instead of the imported source's filename.
            return DocumentTemplate(id: template.id.uuidString, name: name, detail: "Personal template",
                                    filename: "untitled.typ", source: template.source)
        }
    }
}
