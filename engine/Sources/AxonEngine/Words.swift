import Foundation

/// Compares the words of a request with those of a memory. A small table joins English and Russian words with the same meaning,
/// so this needs no model, no memory and almost no time.
enum Words {
    /// One meaning on each line, first its name.
    private static let table = """
        search search find look lookup query result results explore browse найти найди найдите искать ищи поищи поиск результаты
        open open launch start go visit открыть открой откройте запусти запустить зайди перейди
        create create new add make compose write insert создать создай новый новая новое добавь добавить напиши написать
        send send reply forward отправь отправить ответь ответить перешли
        delete delete remove erase trash clear удали удалить убери очисти корзина
        save save export download сохрани сохранить скачай скачать экспорт
        play play resume listen watch включи включить поставь играй воспроизвести слушать смотреть
        pause pause stop пауза останови стоп
        next next forward skip следующий следующая дальше далее вперед
        previous previous back earlier предыдущий назад
        settings settings setting preferences options настройки настройка параметры
        edit edit change rename modify update изменить измени исправь переименуй редактировать
        copy copy duplicate копировать скопируй копия
        paste paste вставить вставь
        share share поделиться поделись
        show show view display see list показать покажи вид список
        close close quit hide exit закрыть закрой выйти скрыть
        sort sort order filter filters сортировка сортировать фильтр фильтры
        select select choose pick mark выбрать выбери отметь
        done done finish complete ok готово завершить ок
        cancel cancel undo отмена отменить отмени
        print print печать распечатай
        message message messages chat text сообщение сообщения чат
        mail mail email inbox letter почта письмо письма входящие
        note note notes заметка заметки
        calendar calendar event events meeting appointment календарь событие встреча встречу
        reminder reminder reminders task tasks todo напоминание напоминания напомни задача задачи
        music music song songs playlist album artist track музыка музыку песня песню плейлист альбом
        video video videos movie film clip channel видео ролик фильм канал
        photo photo photos picture pictures image images gallery фото фотография картинка картинки изображение
        map map maps route directions карта карты карту маршрут
        file file files folder document documents файл файлы папка папку документ документы
        page page pages site website tab window страница сайт вкладка окно
        weather weather forecast погода погоду прогноз
        news news новости
        shop cart basket shop store buy price корзина магазин купить цена
        account account profile sign login аккаунт профиль войти вход
        help help support помощь справка
        translate translate translation переведи перевести перевод перевести
        time time date day today tomorrow week month year время дата день сегодня завтра неделя месяц год
        """
    /// More words that an interface uses. Together with the table, these are the only ones that a learned memory may hold.
    private static let more = """
        all more less menu home library format zoom title name subject body text field box bar button item items row column table sheet
        up down left right top bottom in out on off to from by of and or the a an with for as no yes
        font bold italic underline color size style heading bullet number numbers link comment comments history recent favorite favorites
        category categories type types general advanced details info information about status language sound volume full screen
        allday repeat location invite attachment attachments draft drafts sent archive spam unread read reload refresh
        все еще меню главная библиотека формат название имя тема текст поле кнопка вверх вниз влево вправо и или в на с по из для
        размер цвет шрифт ссылка комментарий комментарии история недавние избранное категория тип подробнее статус язык звук громкость
        """
    private static let meanings: [String: Set<String>] = {
        var all: [String: Set<String>] = [:]
        for line in table.split(separator: "\n") {
            let words = line.split(separator: " ").map(String.init)
            for w in words.dropFirst() { all[stem(w), default: []].insert(words[0]) }
        }
        return all
    }()
    private static let common = Set(meanings.keys).union(more.split(whereSeparator: \.isWhitespace).map { stem(String($0)) })
    /// Words that say nothing about what a request is for.
    private static let empty = Set(
        """
        the a an and or but if of to in on at by for from with as is are was be been it its this that these those i me my mine we you your he she they them
        do does did done not no yes please can could would should will just also then than so what which who when where how why there here have has had
        want need use using always never let get into up out about mean meant say said remember axon
        и или но а если в во на с со к ко по из за от до для о об у же ли бы не нет да это этот эта эти то тот та те я мне меня мой моя мое мои мы ты вы он она они
        что как где когда кто там тут здесь мне нужно надо хочу пожалуйста всегда никогда имел имела ввиду виду запомни аксон
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    static func split(_ s: String) -> [String] {
        s.lowercased().replacingOccurrences(of: "ё", with: "е").split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
    static func stem(_ w: String) -> String {
        var w = w
        func cut(_ endings: [String], keep: Int) { if let e = endings.first(where: { w.hasSuffix($0) && w.count - $0.count >= keep }) { w.removeLast(e.count) } }
        if isCyrillic(w) {
            cut(
                ["ами", "ями", "ого", "его", "ому", "ему", "ыми", "ими", "ах", "ях", "ов", "ев", "ей", "ой", "ий", "ый", "ая", "яя", "ое", "ее", "ые", "ие", "ую", "юю", "ом", "ем", "ам", "ям", "ть"],
                keep: 3)
            cut(["а", "я", "о", "е", "и", "ы", "у", "ю", "ь", "й"], keep: 3)
        } else {
            if !w.hasSuffix("ss") { cut(["s"], keep: 3) }
            cut(["ing", "ed"], keep: 3)
            cut(["e"], keep: 3)
        }
        return w
    }
    private static func isCyrillic(_ w: String) -> Bool { w.unicodeScalars.contains { (0x400...0x4FF).contains($0.value) } }

    /// The words of a text that say something, and what they mean.
    struct Bag {
        let stems: Set<String>, meanings: Set<String>, sounds: Set<String>
        init(_ s: String) {
            let words = Words.split(s).filter { !Words.empty.contains($0) }
            stems = Set(words.map(Words.stem))
            meanings = stems.reduce(into: []) { $0.formUnion(Words.meanings[$1] ?? []) }
            sounds = Set(words.filter(Words.isCyrillic).compactMap(Words.sound))
        }
        /// Whether the text has this name, also when it is a Latin name in Cyrillic letters.
        func names(_ name: String) -> Bool {
            let words = Words.split(name).filter { !Words.empty.contains($0) }
            return !words.isEmpty
                && words.allSatisfy { w in
                    let s = Words.stem(w)
                    return stems.contains(s) || Words.sound(w).map(sounds.contains) == true || !meanings.isDisjoint(with: Words.names[s] ?? [])
                }
        }
        /// How much of a request is in this text. A word counts 1, and a word with only the same meaning less, because "open" fits too much.
        func overlap(_ request: Bag) -> Double {
            let same = stems.intersection(request.stems)
            let plain = same.filter { !Words.verbs.isSuperset(of: Words.meanings[$0] ?? [""]) }.count
            let covered = same.reduce(into: Set<String>()) { $0.formUnion(Words.meanings[$1] ?? []) }
            let nouns = meanings.intersection(request.meanings).subtracting(Words.verbs).subtracting(covered)
            let does = !meanings.intersection(request.meanings).intersection(Words.verbs).isEmpty
            return Double(plain + nouns.count) + (does ? 0.4 : 0)
        }
    }
    /// Meanings that say what to do, not with what.
    static let actions: Set<String> = [
        "search", "open", "create", "send", "delete", "save", "play", "pause", "next", "previous", "edit", "copy", "paste", "share", "show", "close", "sort", "select", "print", "translate",
    ]
    /// Meanings that are in most requests.
    private static let verbs: Set<String> = ["search", "open", "create", "show", "edit", "select", "done", "time", "page", "play", "next"]
    /// Apps are often called by what they are for, such as "почта" for Mail.
    private static let names: [String: Set<String>] = Dictionary(
        uniqueKeysWithValues: ["mail", "note", "calendar", "reminder", "music", "photo", "map", "file", "message", "weather", "news"].map { (stem($0), [$0]) })

    /// The consonants of a word in Latin letters, so that "ютуб" fits "youtube". Nil when too few are left to tell words apart.
    private static func sound(_ w: String) -> String? {
        var s = w
        if isCyrillic(s) {
            for (a, b) in [("ш", "s"), ("щ", "s"), ("ч", "c"), ("ж", "z"), ("х", "h"), ("ц", "c"), ("ю", "y"), ("я", "y"), ("кс", "x")] { s = s.replacingOccurrences(of: a, with: b) }
            s = s.applyingTransform(.toLatin, reverse: false)?.applyingTransform(.stripDiacritics, reverse: false) ?? s
        }
        for (a, b) in [("sh", "s"), ("ch", "c"), ("ph", "f"), ("ck", "k"), ("c", "k"), ("q", "k"), ("w", "v")] { s = s.replacingOccurrences(of: a, with: b) }
        var out = ""
        for c in s where c.isASCII && c.isLetter && !"aeiou".contains(c) && out.last != c { out.append(c) }
        return out.count >= 3 ? out : nil
    }

    /// Whether a text has only words that interfaces use, so that no name, address or message can be in it.
    static func isPlain(_ label: String) -> Bool {
        let words = split(label)
        return !words.isEmpty && words.count <= 4 && label.count <= 40 && !label.contains { "@/\\<>{}[]:".contains($0) } && words.allSatisfy { common.contains(stem($0)) }
    }
}
