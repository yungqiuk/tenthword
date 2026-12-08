import SwiftUI
import SwiftData
import ReaderCore

/// Экран чтения.
///
/// Страницы считает TextKit 2 под настоящий размер экрана: страница кончается
/// там, где очередная строка не поместилась по высоте. Отсюда два следствия.
/// Позиция читателя хранится смещением в исходном тексте, а не номером
/// страницы: сменил шрифт — номера поехали, а место в книге осталось тем же.
/// И вёрстка пересчитывается при смене оформления, процента перевода
/// и размера окна — в фоне, потому что на романе это сотни миллисекунд.
struct ReaderView: View {

    @Bindable var book: Book

    @Environment(\.modelContext) private var context
    @Environment(Theme.self) private var theme
    @Environment(TrialGuard.self) private var trial
    @Environment(DictionaryProvider.self) private var dictionaries
    @Environment(\.dismiss) private var dismiss

    @Query private var vocabulary: [VocabularyRecord]

    @State private var prepared: PreparedText?
    @State private var plan: TranslationPlan?

    /// Текст книги держим в состоянии: читать файл с диска на каждую
    /// перерисовку — верный способ получить рывки на каждом кадре.
    @State private var source = ""

    /// Книга с подстановками и её разбивка на страницы.
    @State private var rendered: RenderedBook?
    @State private var pageStarts: [Int] = []
    @State private var pageIndex = 0

    /// Размер одной колонки, под который посчитана вёрстка.
    @State private var layoutSize: CGSize = .zero

    /// Сколько страниц показано разом: одна или книжный разворот из двух.
    @State private var columns = 1
    @State private var isLoading = true
    @State private var isPaginating = false
    @State private var tapped: Candidate?
    @State private var showsRing = false
    @State private var showsAppearance = false
    @State private var showsPaywall = false
    @State private var glossZoneWarningShown = false

    /// Смещение пальца при перелистывании и размер экрана, на который
    /// уезжает страница. Оба нужны, чтобы анимация шла за пальцем,
    /// а не проигрывалась вслепую после отпускания.
    @State private var dragOffset: CGFloat = 0
    @State private var screenSpan: CGSize = .zero

    var body: some View {
        ZStack(alignment: .bottom) {
            theme.background.ignoresSafeArea()

            if isLoading {
                ProgressView().tint(theme.accent)
            } else {
                page
            }

            if showsRing { ringPanel }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar { toolbar }
        .task { await load() }
        .onAppear { trial.beginReadingSession() }
        .onDisappear { trial.endReadingSession(); save() }
        .onChange(of: style) { Task { await rebuildLayout() } }
        .sheet(item: $tapped) { candidate in
            WordCard(candidate: candidate, theme: theme) { action in
                handle(action, for: candidate)
            }
            .presentationDetents([.height(240)])
        }
        .sheet(isPresented: $showsPaywall) { PaywallView() }
        .sheet(isPresented: $showsAppearance) { ReadingAppearanceSheet() }
        .alert("Дальше — подстрочник", isPresented: $glossZoneWarningShown) {
            Button("Понятно") {}
        } message: {
            Text("Выше 60% переводятся и служебные слова. Текст станет английским "
                 + "с русской грамматикой: «Today morning I got up from bed». "
                 + "Читать можно, догадываться из контекста — уже почти не из чего.")
        }
    }

    // MARK: - Текст

    /// Соседние развороты держим смонтированными: только так перелистывание
    /// может идти за пальцем, а не проигрываться после отпускания.
    /// Разворот обозначается номером своей первой страницы.
    private var visibleSheets: [Int] {
        [pageIndex - columns, pageIndex, pageIndex + columns]
            .filter { pageStarts.indices.contains($0) }
    }

    /// Страницы одного разворота. В конце книги вторая колонка может
    /// не набраться — тогда разворот состоит из одной страницы.
    private func pages(ofSheet start: Int) -> [Int] {
        (start..<(start + columns)).filter { pageStarts.indices.contains($0) }
    }

    private var page: some View {
        GeometryReader { geometry in
            let layout = ReadingColumn.layout(in: geometry.size, spread: theme.twoColumns)
            ZStack {
                ForEach(visibleSheets, id: \.self) { start in
                    HStack(spacing: ReadingColumn.gutter) {
                        ForEach(pages(ofSheet: start), id: \.self) { index in
                            PageView(attributed: attributed(ofPage: index)) { ordinal in
                                tapped = plan?.candidate(atOrdinal: ordinal)
                            }
                            .frame(width: layout.column.width,
                                   height: layout.column.height,
                                   alignment: .topLeading)
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 18)
                    .offset(shift(ofSheet: start))
                }
            }
            // Полоса страниц ровно в одну страницу шириной, и подрезка по ней:
            // иначе соседняя страница просвечивает сквозь верхнюю панель
            // и вылезает на поля широкого экрана.
            .frame(width: layout.content.width, height: layout.content.height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(turnGesture)
            // В развороте полоса у́же экрана — значит, её надо поставить
            // посередине, а не прижать к левому краю.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: layout) {
                screenSpan = layout.content
                // Поворот экрана, переключение разворота или первый показ:
                // страницы считаются под конкретную ширину колонки.
                guard layout.column.width > 1, layout.column.height > 1,
                      layout.column != layoutSize || layout.columns != columns else { return }
                layoutSize = layout.column
                columns = layout.columns
                pageIndex = alignedPage(pageIndex)
                await rebuildLayout()
            }
        }
    }

    /// Текст одной страницы. Вырезается из готовой книги — сборка целиком
    /// делается один раз на изменение процента, а не на каждый перелистыв.
    private func attributed(ofPage index: Int) -> NSAttributedString {
        guard let rendered, pageStarts.indices.contains(index) else {
            return NSAttributedString()
        }
        let range = BookLayout.range(ofPage: index,
                                     starts: pageStarts,
                                     length: rendered.attributed.length)
        return rendered.attributed.attributedSubstring(from: range)
    }

    /// Оформление, от которого зависит вёрстка. Меняется — страницы пересчитываются.
    private var style: ReadingStyle {
        ReadingStyle(font: theme.readingUIFont,
                     textColor: UIColor(theme.text),
                     accentColor: UIColor(theme.accent),
                     lineSpacing: theme.lineSpacing,
                     marker: theme.marker,
                     textAlign: theme.textAlign)
    }

    // MARK: - Перелистывание

    /// Насколько далеко уезжает страница: во всю ширину или во всю высоту.
    private var span: CGFloat {
        theme.pageTurn == .horizontal ? screenSpan.width : screenSpan.height
    }

    /// Положение разворота относительно текущего. Соседние стоят ровно
    /// на экран в стороне и въезжают следом за пальцем.
    private func shift(ofSheet start: Int) -> CGSize {
        let delta = CGFloat((start - pageIndex) / columns) * span + dragOffset
        return theme.pageTurn == .horizontal
            ? CGSize(width: delta, height: 0)
            : CGSize(width: 0, height: delta)
    }

    private var turnGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                dragOffset = resisted(travel(value.translation))
            }
            .onEnded { value in
                let travelled = travel(value.translation)
                let predicted = travel(value.predictedEndTranslation)
                // Либо утащили заметно, либо бросили с размаху — оба случая
                // читатель считает перелистыванием.
                let decided = abs(travelled) > span * 0.22 || abs(predicted) > span * 0.6
                if decided, travelled != 0 {
                    turnPage(forward: travelled < 0)
                } else {
                    settle()
                }
            }
    }

    /// Смещение вдоль той оси, по которой листаем.
    private func travel(_ translation: CGSize) -> CGFloat {
        theme.pageTurn == .horizontal ? translation.width : translation.height
    }

    /// На первой и последней странице палец вязнет — вместо мёртвого упора.
    private func resisted(_ raw: CGFloat) -> CGFloat {
        let beforeFirst = pageIndex == 0 && raw > 0
        let afterLast = pageIndex + columns >= pageStarts.count && raw < 0
        return (beforeFirst || afterLast) ? raw / 3 : raw
    }

    private func settle() {
        withAnimation(.interactiveSpring(response: 0.3, dampingFraction: 0.86)) {
            dragOffset = 0
        }
    }

    func turnPage(forward: Bool) {
        let next = pageIndex + (forward ? columns : -columns)
        guard pageStarts.indices.contains(next) else { settle(); return }

        // Бесплатный лимит считается перелистываниями, а не временем на экране.
        // На развороте открываются две страницы — и засчитываются обе,
        // иначе на планшете бесплатный день оказался бы вдвое длиннее.
        if forward {
            var allowed = true
            for _ in 0..<columns where !trial.registerPageTurn() { allowed = false }
            guard allowed else {
                settle()
                showsPaywall = true
                return
            }
        }

        // Страница доезжает до края, и только потом лента переставляется
        // на новую середину — иначе видно рывок.
        withAnimation(.easeOut(duration: 0.26)) {
            dragOffset = forward ? -span : span
        } completion: {
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                pageIndex = next
                dragOffset = 0
            }
            rememberPosition()
        }
    }

    /// Номер страницы для панели. На развороте — обе: «12–13 / 560».
    private var pageLabel: String {
        let total = max(pageStarts.count, 1)
        let last = min(pageIndex + columns, total)
        let shown = last > pageIndex + 1 ? "\(pageIndex + 1)–\(last)" : "\(pageIndex + 1)"
        return isPaginating ? "\(shown) / …" : "\(shown) / \(total)"
    }

    /// Разворот всегда начинается со страницы, кратной числу колонок, —
    /// иначе при повороте экрана текст съезжает на колонку.
    private func alignedPage(_ index: Int) -> Int {
        max(0, index - index % columns)
    }

    /// Позиция читателя — смещение в исходном тексте книги.
    private func rememberPosition() {
        guard let rendered, pageStarts.indices.contains(pageIndex) else { return }
        book.readingOffset = rendered.sourceOffset(forRendered: pageStarts[pageIndex])
        save()
    }

    // MARK: - Кольцо

    private var ringPanel: some View {
        VStack(spacing: 12) {
            PercentRing(percent: Binding(
                get: { book.translationPercent },
                set: { newValue in
                    if RingScale.isGlossZone(newValue),
                       !RingScale.isGlossZone(book.translationPercent),
                       !UserDefaults.standard.bool(forKey: "warned.glossZone") {
                        UserDefaults.standard.set(true, forKey: "warned.glossZone")
                        glossZoneWarningShown = true
                    }
                    book.translationPercent = newValue
                    rebuildPlan()
                }
            ), diameter: 170, accent: theme.accent,
               track: theme.text.opacity(0.15), label: theme.text)

            if let plan {
                Text(footnote(for: plan))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.text.opacity(0.55))
            }

            Button("Готово") { withAnimation { showsRing = false } }
                .font(.subheadline)
                .foregroundStyle(theme.accent)
        }
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial)
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 20, topTrailingRadius: 20))
        .transition(.move(edge: .bottom))
    }

    /// На высоких процентах фактическая доля меньше запрошенной: часть слов
    /// просто нет в словаре. Врать круглой цифрой нельзя.
    private func footnote(for plan: TranslationPlan) -> String {
        if plan.actualPercent < plan.percent {
            return "\(plan.actualPercent)% фактически · \(plan.untranslatableCount) слов нет в словаре"
        }
        return "\(plan.translatedCount) из \(plan.totalWords) слов"
    }

    // MARK: - Панель инструментов

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            // Пока книга досчитывается, вместо числа страниц — многоточие:
            // растущее на глазах «560» читалось бы как сбой.
            Text(pageLabel)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(theme.text.opacity(0.6))
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                withAnimation { showsRing.toggle() }
            } label: {
                Image(systemName: "circle.dashed.inset.filled")
            }
            .accessibilityLabel("Доля перевода")
        }
        // Шрифт и тему крутят по ходу чтения, а нижняя панель вкладок
        // здесь спрятана — без этой кнопки пришлось бы выходить из книги.
        ToolbarItem(placement: .topBarLeading) {
            Button {
                showsAppearance = true
            } label: {
                Image(systemName: "textformat.size")
            }
            .accessibilityLabel("Оформление")
        }
    }

    // MARK: - Загрузка и пересчёт

    private func load() async {
        defer { isLoading = false }

        if case .free(let pagesLeft) = trial.state, pagesLeft <= 0 {
            showsPaywall = true      // бесплатные страницы на сегодня кончились
            return
        }
        await buildPrepared()
    }

    private func buildPrepared() async {
        guard let engine = dictionaries.makeEngine(learnedLemmas: learnedLemmas),
              let text = try? BookStorage.loadText(book.fileName) else { return }

        // Разбор книги — почти секунда на романе.
        // На главном потоке ему делать нечего.
        let started = Date()
        let result = await Task.detached(priority: .userInitiated) {
            engine.prepare(text)
        }.value
        #if DEBUG
        print("⏱ разбор \(text.count) знаков: \(Int(Date().timeIntervalSince(started) * 1000)) мс")
        #endif

        source = text
        prepared = result
        plan = result.plan(percent: book.translationPercent)
        await rebuildLayout()
    }

    private func rebuildPlan() {
        plan = prepared?.plan(percent: book.translationPercent)
        Task { await rebuildLayout() }
    }

    /// Пересобирает книгу с подстановками и заново считает страницы.
    ///
    /// Вызывается при открытии, смене процента, смене оформления и повороте
    /// экрана. Вся работа — в отдельной задаче: TextKit верстает роман
    /// за сотни миллисекунд, и держать на это главный поток нельзя.
    ///
    /// Разбивка приходит порциями. Читателю нужна его страница, а не последняя
    /// страница книги, поэтому показываем текст, как только посчитан кусок,
    /// в котором эта страница лежит; остальное досчитывается в фоне.
    private func rebuildLayout() async {
        guard let prepared, let plan, !source.isEmpty,
              layoutSize.width > 1, layoutSize.height > 1 else { return }

        isPaginating = true
        defer { isPaginating = false }

        let openedAt = Date()
        let text = source
        let size = layoutSize
        let currentStyle = style
        let offset = book.readingOffset

        let renderedBook = await Task.detached(priority: .userInitiated) {
            let renderStarted = Date()
            let result = BookLayout.render(source: text,
                                           prepared: prepared,
                                           plan: plan,
                                           style: currentStyle)
            #if DEBUG
            print("⏱ сборка текста: \(Int(Date().timeIntervalSince(renderStarted) * 1000)) мс")
            #endif
            return result
        }.value

        // Возвращаем читателя на то же место книги, а не на тот же номер страницы.
        let target = renderedBook.renderedOffset(forSource: offset)
        let attributed = renderedBook.attributed

        let portions = AsyncStream<[Int]> { continuation in
            Task.detached(priority: .userInitiated) {
                let paginateStarted = Date()
                let starts = BookLayout.pageStarts(for: attributed, size: size) { partial in
                    continuation.yield(partial)
                }
                #if DEBUG
                print("⏱ разбивка на \(starts.count) страниц: "
                      + "\(Int(Date().timeIntervalSince(paginateStarted) * 1000)) мс")
                #endif
                continuation.yield(starts)
                continuation.finish()
            }
        }

        rendered = renderedBook
        var settledOnPage = false
        var complete: [Int] = []

        for await starts in portions {
            complete = starts
            guard !settledOnPage else { continue }

            // Ждём порцию, в которую попало место читателя. Начала страниц
            // назад не меняются, поэтому номер, посчитанный по куску,
            // останется верным и после того, как досчитается остальное.
            pageStarts = starts
            if starts.last ?? 0 > target {
                pageIndex = alignedPage(starts.lastIndex { $0 <= target } ?? 0)
                settledOnPage = true
                isLoading = false
                #if DEBUG
                print("⏱ страница на экране, посчитано \(starts.count): "
                      + "\(Int(Date().timeIntervalSince(openedAt) * 1000)) мс")
                #endif
            }
        }

        // Показали страницу — дальше молчим до конца счёта: перерисовывать
        // экран на каждой порции незачем, читатель за 0,4 секунды
        // до двадцатой страницы не долистает.
        pageStarts = complete
        if !settledOnPage {
            pageIndex = alignedPage(complete.lastIndex { $0 <= target } ?? 0)
        }
    }

    private var learnedLemmas: Set<String> {
        Set(vocabulary.filter(\.isLearned).map(\.lemma))
    }

    private func save() {
        try? context.save()
    }

    // MARK: - Карточка слова

    private func handle(_ action: WordCard.Action, for candidate: Candidate) {
        let record = vocabulary.first { $0.lemma == candidate.lemma }
            ?? {
                let fresh = VocabularyRecord(lemma: candidate.lemma,
                                             english: candidate.english,
                                             gloss: candidate.gloss)
                context.insert(fresh)
                return fresh
            }()

        switch action {
        case .lookedUp:
            // Карточку просто открыли — она остаётся на экране.
            record.lookups += 1
            record.lastSeenAt = .now
        case .markLearned:
            record.isLearned = true
            tapped = nil
            Task { await buildPrepared() }   // слово освободило свой процент
        }
        save()
    }
}

/// Как книга раскладывается по экрану: одна колонка или книжный разворот.
///
/// Разворот — только в альбомной ориентации и только если место есть.
/// Решает форма экрана, а не класс устройства: то же правило само собой
/// отрабатывает в половине экрана при многозадачности.
enum ReadingColumn {

    /// Промежуток между колонками, он же поле у края.
    static let gutter: CGFloat = 44

    /// У́же этого вторую колонку не ставим: лучше одна нормальная.
    static let minimumMeasure: CGFloat = 440

    /// Есть ли на этом устройстве смысл в развороте. Телефон заперт
    /// в портретной ориентации — там делить нечего, и переключателя
    /// в настройках быть не должно.
    static var spreadPossible: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    /// Поля вокруг текста: 22 по бокам и 18 сверху и снизу.
    static let horizontalPadding: CGFloat = 44
    static let verticalPadding: CGFloat = 36

    /// Размеры одной колонки и всей полосы вместе с полями.
    struct Layout: Equatable {
        let columns: Int
        let column: CGSize
        let content: CGSize
    }

    static func layout(in screen: CGSize, spread: Bool) -> Layout {
        let available = CGSize(width: screen.width - horizontalPadding,
                               height: screen.height - verticalPadding)

        // Портретный экран не делим никогда: две узкие колонки в столбик
        // читаются хуже одной широкой.
        let landscape = available.width > available.height
        let fitsTwo = spread && landscape
            && available.width >= minimumMeasure * 2 + gutter
        let count = fitsTwo ? 2 : 1
        let width = fitsTwo ? (available.width - gutter) / 2 : available.width

        return Layout(
            columns: count,
            column: CGSize(width: width, height: available.height),
            content: CGSize(width: width * CGFloat(count)
                                + CGFloat(count - 1) * gutter + horizontalPadding,
                            height: available.height + verticalPadding))
    }
}
