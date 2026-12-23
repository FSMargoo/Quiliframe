import Foundation

struct DocumentTemplate: Identifiable, Sendable {
    let id: String
    let name: String
    let detail: String
    let symbol: String
    let filename: String
    let source: String

    static let blank = DocumentTemplate(
        id: "blank", name: "Blank document", detail: "Start with a clean page", symbol: "doc", filename: "untitled.typ", source: ""
    )

    static let article = DocumentTemplate(
        id: "article", name: "Basic Article", detail: "An essay or short paper", symbol: "text.page", filename: "article.typ",
        source: """
        #set page(paper: "a4", margin: 26mm, numbering: "1")
        #set text(font: "Libertinus Serif", size: 11pt)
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
        id: "notes", name: "Math notes", detail: "Definitions, proofs, and equations", symbol: "function", filename: "math-notes.typ",
        source: """
        #set page(paper: "a4", margin: 25mm, numbering: "1")
        #set text(font: "Libertinus Serif", size: 12pt)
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
        id: "studio", name: "Advanced Mathematics", detail: "A sample mathematics notebook", symbol: "function", filename: "advanced_math.typ",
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

    static let all: [DocumentTemplate] = [.blank, .article, .notes, .studio]
}
