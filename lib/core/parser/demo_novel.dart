import 'package:uuid/uuid.dart';
import '../models/book_models.dart';
import 'book_parser.dart';

ParsedBookResult createSampleNovel() {
  const uuid = Uuid();
  final bookId = uuid.v4();
  final now = DateTime.now().millisecondsSinceEpoch;

  const ch1 = '''细雨落在青石板街上，远处的钟楼敲响了第九下。林墨合上手中泛黄的旧笔记，抬头望向雨幕深处那盏昏黄的煤油灯。

“你还是来了。”苏晚撑着一把油纸伞，从廊檐的阴影里走出来，声音轻得几乎融进雨声里，“我以为你昨晚看过那封信后，就会离开北城。”

林墨微微一笑，将笔记收入大衣内袋，目光平静：“信里少了一页。如果我不来，怎么知道当年档案馆失火的真相？”

苏晚停在三步之外，指尖微微收紧。雨滴顺着伞骨滑落，在石阶上溅开细碎的水花。

“真相往往比遗忘更沉重。”她低声说，“跟我来吧，老周已经在旧书局等我们了。记住，进去以后，无论看见什么，都不要碰柜台后的那台留声机。”

两人一前一后穿过狭窄的巷口。路灯把他们的影子拉得很长，巷子尽头的木门虚掩着，门缝里透出一缕温暖的橘色灯光，还隐约飘来陈年纸张与松烟墨的味道。''';

  const ch2 = '''推开旧书局的木门，门楣上的铜铃发出一声清脆的轻响。屋内比外面暖和得多，四面墙全是顶天立地的胡桃木书架，密密麻麻排满了线装书与精装典籍。

老周坐在柜台后，戴着一副圆框老花镜，手里正擦拭着一枚黄铜怀表。听见脚步声，他连头也没抬。

“迟到了七分钟。”老周慢条斯理地开口，声音沙哑而沉稳，“年轻人，现在的夜色可不比从前安全。”

“路上绕了两条街。”林墨走到柜台前，把旧笔记平摊在桌面上，“周叔，这本笔记的最后一页，是不是在你这里？”

老周终于抬起眼，透过镜片打量了林墨片刻，随后叹了口气，转身从身后的抽屉里取出一个火漆封口的牛皮纸袋。

“你可以看，但看完之后，必须决定是把它带走，还是永远留在这里。”老周将纸袋推到林墨面前，“记住，有些故事一旦翻开第一页，就没有回头路了。”

苏晚站在一旁，目光落在柜台角落那台沉默的留声机上，轻声提醒道：“时间不多了，外面的雨快停了。”''';

  final chapters = [
    ChapterRecord(
      id: uuid.v4(),
      bookId: bookId,
      chapterIdx: 0,
      title: '第一章 雨夜旧书局',
      content: ch1,
    ),
    ChapterRecord(
      id: uuid.v4(),
      bookId: bookId,
      chapterIdx: 1,
      title: '第二章 消失的一页',
      content: ch2,
    ),
  ];

  final book = Book(
    id: bookId,
    title: '雨夜旧书局（内置体验样章）',
    author: '静阅示例',
    format: BookFormat.txt,
    filePath: 'builtin://sample_novel',
    totalChapters: chapters.length,
    lastReadAt: now,
    updatedAt: now,
  );

  return ParsedBookResult(book: book, chapters: chapters);
}
