import SwiftUI

struct AppHelpBlock: Identifiable {
    let id = UUID()
    let title: String
    let text: String?
    let bullets: [String]

    init(_ title: String, text: String? = nil, bullets: [String] = []) {
        self.title = title
        self.text = text
        self.bullets = bullets
    }
}

struct AppHelpTopic: Identifiable {
    let id: String
    let title: String
    let icon: String
    let summary: String
    let blocks: [AppHelpBlock]
}

enum AppHelpContent {
    static let topics: [AppHelpTopic] = [
        AppHelpTopic(
            id: "start",
            title: "开始使用",
            icon: "sparkles",
            summary: "表格工具把多个 Unity/Luban 工程的配置表、导表和版本检查集中在一个 macOS 工作区中。",
            blocks: [
                AppHelpBlock("第一次使用", text: "打开工具后，点击顶部“选择 Project 目录”，选择包含一个或多个工程的目录。工具会递归寻找 gen.sh、gen_plus.sh 或 gen_for_command.sh，并检查它所在目录是否有 luban.conf。表格目录由 luban.conf 里的 dataDir 决定。"),
                AppHelpBlock("项目结构示例", text: "传统工程：\n<项目目录>/Config/gen.sh\n<项目目录>/Config/luban.conf\n<项目目录>/Config/Datas/\n\n嵌套工程：\n<仓库>/trunk/LubanConfig/gen.sh\n<仓库>/trunk/LubanConfig/luban.conf\n<仓库>/trunk/LubanConfig/Datas/"),
                AppHelpBlock("项目 Tab", bullets: [
                    "顶部项目 Tab 用来切换当前工程，配置表、多语言和导表日志会跟随当前项目。",
                    "拖动本地项目和云端项目之间的分隔条可调宽度，下次启动会恢复上次的位置。双击分隔条可恢复等宽，也可以用每栏的列表按钮直接切换项目。",
                    "点击项目栏右侧的“管理项目”按钮，设置项目备注名并用上下箭头排布顺序；TAB 右键可以快速向前或向后移动。保存后立即生效，重启和重新扫描后保留。",
                    "备注留空恢复原工程名；鼠标停在 TAB 上可查看原名与完整路径。新发现的项目追加到末尾。系统“表格工具”菜单和设置菜单也提供“管理项目”入口。",
                    "项目列表会保存到本机，下次启动优先读取缓存，不必每次完整扫描；新增或移动工程后再点击“重新扫描工程”。",
                    "同名工程会使用完整路径区分，不会因为名称相同而互相覆盖。"
                ])
            ]
        ),
        AppHelpTopic(
            id: "gitlab",
            title: "公司 GitLab 项目",
            icon: "cloud",
            summary: "从项目栏右侧连接 GitLab，读取具有权限且配置结构完整的项目。",
            blocks: [
                AppHelpBlock("登录", text: "在浏览器完成公司 GitLab 登录和 2FA，创建只勾选 read_api 的访问令牌，再粘贴到工具的登录窗口。记住登录时，令牌存入 macOS 钥匙串。"),
                AppHelpBlock("使用云端项目", text: "工具按仓库地址排除本地已有项目。右侧可加载更多项目或搜索仓库。在云端项目中可只读查看配置表、试听音频，并与本地项目或另一云端分支对比。"),
                AppHelpBlock("缓存与刷新", text: "记住登录后，重新打开工具会恢复已有项目列表，同一提交复用目录和已经下载的文件。需要最新内容时，手动刷新项目列表或当前分支。"),
                AppHelpBlock("退出登录", text: "在项目栏右侧的 GitLab 账户菜单退出，工具会清除已保存的令牌和当前账号的缓存。")
            ]
        ),
        AppHelpTopic(
            id: "audio",
            title: "试听与导入音频",
            icon: "waveform",
            summary: "在音频工作区浏览当前项目的音乐和音效，导入文件时自动生成 AudioConfig。",
            blocks: [
                AppHelpBlock("试听", text: "切换顶部项目后打开“音频”。点击每行的播放按钮，使用底栏暂停、拖动进度或调整试听音量。试听中按 ↑ 或 ↓ 切换到当前列表的上一条或下一条音频。循环播放当前音频默认开启，可在底栏关闭。OGG 默认归为音乐，WAV 通常归为音效。"),
                AppHelpBlock("导入", text: "点“导入音频”或把多个文件拖到音频工作区任意位置。要跨项目导入，选中一条或多条音频，右键选择“导入音频到其他项目”。确认目标目录后点击“导入并生成配置”。"),
                AppHelpBlock("替换已有音频", text: "向当前本地项目导入文件时，同名文件默认跳过。若只有一个同名、同格式的目标，在清单里选“替换”，点击“检查替换”，核对项目和路径后点击“确认替换”。原路径、Unity Meta 和 AudioConfig 会保留。"),
                AppHelpBlock("从 GitLab 导入", text: "在云端项目的音频列表选中一条或多条音频，从顶部或右键菜单选择“导入到本地项目”。选定项目和目录后，工具会下载当前分支的音频原文件，并在本地生成 AudioConfig。"),
                AppHelpBlock("给已有音频补配置", text: "筛选“待处理”。已有 Unity Meta 的音频可以逐行点“生成配置”，或直接点击顶部工具栏的“补全配置”一键为所有缺失项批量生成 AudioConfig。")
            ]
        ),
        AppHelpTopic(
            id: "schedule",
            title: "活动排期",
            icon: "calendar.day.timeline.left",
            summary: "当当前项目包含 TbOldActivity / TbActivity / TbBattlePass / TbCollectionCardSeason 等活动时间轴配置表时，自动显示横向甘特图排期工作区。",
            blocks: [
                AppHelpBlock("查看与对照", bullets: [
                    "按真实配置表推演卡牌赛季、BattlePass、新框架活动、季节/一次性活动、周期循环、常驻（∞）与周循环活动，支持在主表（IAP）与 IAA 变体间切换。",
                    "顶部提供美国节假日对照带与快捷跳转菜单，底部显示大活动日并发热力条，辅助检查排期冲突。",
                    "可通过工具栏第二行快速切换「仅看本窗口」「隐藏已结束」「显示期号」「常驻」「周循环」「延长期」以及「屏蔽管理」（仅本机隐藏，不修改原表）。"
                ]),
                AppHelpBlock("拖拽与编辑", bullets: [
                    "单击任意一期排期条即可高亮选中并在右侧编辑详情；再次点击已选中条、点击空白处或按 Esc 取消选中。",
                    "拖动排期条中部可平移日期，拖动左右边缘可调整持续天数；右键菜单支持快捷设时长、平移、拆出单期、复制新一期、设为常驻或删除。",
                    "左侧轨道支持拖动或使用上下按钮自由调整上下排序，仅保存为本机视图偏好，不修改表内 ID；点「恢复ID排序」可一键还原。"
                ]),
                AppHelpBlock("写回与导出", text: "改动过且尚未写回的排期会以醒目的橙色斜纹与左侧「已改」标签提示，支持 ⌘Z / ⇧⌘Z 撤销重做与外部修改自动感知。点击底部并发日格或左下角并发统计可查看当日重叠活动清单；点击工具栏「导出」可导出 2× 高清自动分段排期海报（PNG）、单行全景长图或 CSV 明细。点击右上角「写回表」（⌘S）将增删改原子写回原 Excel 文件。")
            ]
        ),
        AppHelpTopic(
            id: "tables",
            title: "浏览配置表",
            icon: "tablecells",
            summary: "在配置表工作区中快速定位表格，单击预览，双击用系统默认表格应用打开。",
            blocks: [
                AppHelpBlock("查找和收藏", bullets: [
                    "左侧搜索框支持按表名或相对路径查找。",
                    "点击星标收藏常用表，再次点击可以只看收藏。",
                    "列表使用稳定的正常配色和路径顺序，不会因为打开次数改变颜色或排序。"
                ]),
                AppHelpBlock("打开方式", bullets: [
                    "多表并排关闭时，单击表格只在当前预览区切换，不会不断增加标签。",
                    "双击列表中的表格会使用系统默认应用打开原文件。",
                    "“添加表格”可以把其他项目中的同名表或外部表格加入工作区。"
                ]),
                AppHelpBlock("自动刷新", text: "工具会定时检查已打开文件的外部变化。没有未保存编辑时会自动刷新；有未保存编辑时会保留当前内容并提示冲突，不会静默覆盖。")
            ]
        ),
        AppHelpTopic(
            id: "edit",
            title: "编辑、复制与填充",
            icon: "pencil.and.scribble",
            summary: "工具内编辑面向 XLSX 配置表，支持公式、行列选择、复制粘贴、填充柄和撤销重做。",
            blocks: [
                AppHelpBlock("编辑单元格", bullets: [
                    "单击单元格后直接输入，会替换原内容；连续输入文字、数字或中文时会继续追加。",
                    "双击单元格进入带光标的编辑状态，按 Enter 提交；按 Shift + Enter 在光标处插入换行并继续编辑。",
                    "编辑框先临时向右扩展，到当前表格面板边缘后自动折行并增高；靠近底边时向上避让，特别长的内容可在框内滚动。冻结行列也能展开，结束编辑后恢复原布局。显示折行不会改写原文，Shift + Enter 和粘贴的真实换行会保留。",
                    "公式单元格未选中时显示计算结果，选中后顶部内容栏和当前单元格显示原始公式，可以直接修改。工具本身不负责重新计算公式。"
                ]),
                AppHelpBlock("复制内容", bullets: [
                    "拖选矩形区域后按 ⌘C，再在目标单元格按 ⌘V。复制的是单元格内容和公式，不是整个表文件。",
                    "点击行号可以选择整行，点击列字母可以选择整列，然后复制到其他项目的表格。",
                    "跨项目复制时，先通过“添加表格”打开目标项目的同名表，再粘贴并保存目标表。"
                ]),
                AppHelpBlock("右下角填充柄", bullets: [
                    "拖动选区右下角的小方块可以向下或向右填充；拖动过程中会显示完整待填充区域。",
                    "普通文本默认复制；纯数字、日期，以及文字开头、中间或结尾带编号的内容会自动按序列延续。",
                    "松开后，填充柄旁的“填充选项”可以展开为“复制单元格”或“以序列方式填充”。不展开时使用自动判断。",
                    "多个起始单元格会按各自所在列独立判断，公式会按相对引用规则调整。"
                ]),
                AppHelpBlock("视图调整", bullets: [
                    "工具栏中的缩放按钮、触控板捏合或按住 ⌘/Control 滚轮可以缩放表格；“重置大小”恢复 100%。",
                    "横向滚动表格时，顶部列字母会与单元格同步移动；冻结行列视图也会保持标题与对应区域对齐。",
                    "“自适应”可以适配列宽、行高和换行。长文本的测量有上限，不会让一两个异常单元格撑坏整张表。",
                    "“冻结”菜单支持“一键冻结 Luban 表头（##）”或自定义行列，冻结列与未冻结区上下/左右滚动严格同步；“排序与筛选”可跳过表头按列排序或查看列值分布；“表格体检”可一键查重复主键、类型不匹配和公式错误。",
                    "行头、列头与左上角“行”角标均支持原生右键菜单，可快速批量插入（回车即提交）、克隆行、适配单列宽、按列排序、快捷冻结与删除。",
                    "支持原表 Excel 颜色、原字体族（粗斜体/下划线/删除线）、边框、合并单元格与冻结窗格自动展示（可用工具栏“✓ 格式”一键开关），双击列头右边界可自动适配单列宽度。",
                    "公式栏右侧自动统计选区计数、求和与均值（点击复制求和）；支持 ⌘G 跳转坐标或行号、⌘D 向下填充、⌘R 向右填充、⌘+方向键跳至数据边界、⌘H 查找与替换，以及右键一键克隆配置行。"
                ])
            ]
        ),
        AppHelpTopic(
            id: "multi",
            title: "多表并排",
            icon: "rectangle.split.3x1",
            summary: "适合同时查看两个项目或多个分支中的同名配置表，并把需要的内容互相挪动。",
            blocks: [
                AppHelpBlock("开启和关闭", bullets: [
                    "多表并排默认关闭。关闭时表格以单页预览方式显示，顶部标签用于切换已经打开的表。",
                    "打开“多表并排”后，右侧可以持续添加更多表格，已选中的表格面板会显示蓝色边框。",
                    "每个面板有独立的横向和纵向滚动，不会拖动整个工作区工具栏。"
                ]),
                AppHelpBlock("同名表迁移配置", text: "在当前项目打开源表，点击“添加表格”选择另一个项目的同名表，开启多表并排后框选源表内容并复制，再点击目标表粘贴。最后使用目标表自己的“保存”，不会覆盖整个表文件。"),
                AppHelpBlock("关闭表格", text: "点击表格标签上的叉只关闭该表格标签。若有未保存修改，工具会先询问保存并关闭、取消或不保存。")
            ]
        ),
        AppHelpTopic(
            id: "language",
            title: "多语言工具",
            icon: "character.book.closed",
            summary: "读取当前项目的 TbLanguage.xlsx 或 TbFrameLanguage.xlsx，批量补齐缺失翻译、保存并导表，还可以做翻译一致性检查。",
            blocks: [
                AppHelpBlock("游戏与框架多语言", text: "默认读取游戏主语言表；当前项目存在 TbFrameLanguage.xlsx 时，显示“游戏多语言 / 框架多语言”切换，框架表可以位于 FrameWork 等子目录中。每次进入多语言页签时自动重新读取列表，并更新框架选项；保留当前语言表选择、搜索筛选和未保存草稿，外部修改冲突仍会提示。翻译、保存等任务进行中不打断操作，也可点击“重新读取”手动刷新。顶部会显示当前写入的文件名，全部操作只处理当前选中的语言表。没有框架表的项目不显示该选项。"),
                AppHelpBlock("翻译前设置", text: "第一次使用翻译功能时，工具会提示打开“翻译 API 设置”。每位使用者都需要填写本工具自己的 API Key；Key、API URL 和 Model 会保存在本工具的本机设置中。工具不会读取或复用 TCST 的 Key。"),
                AppHelpBlock("顶部操作", bullets: [
                    "“翻译全部缺失”采用并发翻译处理空白单元格，同时支持“仅翻当前筛选”和失败词条一键“重试失败项”。",
                    "“保存全部”把当前草稿直接写回选中的 TbLanguage.xlsx 或 TbFrameLanguage.xlsx，不生成备份。",
                    "“翻译并导表”完成翻译后自动保存并运行当前项目的导表脚本。",
                    "“AI 一致性检查”检查已有译文与原文含义、占位符和标签是否一致；结果弹窗支持“定位词条”和“一键采纳建议”。"
                ]),
                AppHelpBlock("草稿和冲突", text: "游戏表和框架表的草稿按完整文件路径独立保存，切换语言表、任务中断或应用重启后可以继续。保存前如果原始语言表被其他程序修改，工具会拦截写入并保留草稿，避免覆盖外部修改。")
            ]
        ),
        AppHelpTopic(
            id: "comparison",
            title: "表格对比",
            icon: "arrow.left.arrow.right",
            summary: "上线前比较历史版本与当前版本的全部配置表数据，完整展示表格并标记增删改。",
            blocks: [
                AppHelpBlock("文件夹对比", bullets: [
                    "选择历史版本目录和当前版本目录，工具会递归匹配所有 XLSX、XLSM、CSV、TSV 等表格。",
                    "选中文件后可以切换工作表查看完整内容，不只显示差异单元格。",
                    "红色表示删除，绿色表示新增，紫色表示修改；变化的行号和列号也会同步着色。"
                ]),
                AppHelpBlock("Git 历史对比", text: "切换到 Git 历史对比后，工具跟随顶部当前项目读取本地 .git、分支和配置表提交。可以按提交或时间选择历史版本，历史快照和当前工作区（包括未提交表格修改）进行比较。工具不会 checkout、pull、reset 或修改项目。"),
                AppHelpBlock("检查和导出", bullets: [
                    "点击“已检查”记录当前差异文件的复核进度，顶部会显示已检查数量。",
                    "支持对比表格搜索、缩放、重置大小和导出完整差异 CSV 报告。",
                    "对比工作区是只读的，不会写入历史目录或当前版本源表。"
                ])
            ]
        ),
        AppHelpTopic(
            id: "export",
            title: "一键导表",
            icon: "play.circle",
            summary: "直接调用工程自己的导表脚本，不需要先打开 Unity；脚本输出和错误会实时显示。",
            blocks: [
                AppHelpBlock("开始导表", text: "选择顶部项目 Tab 后，点击右上角“导表”。如果当前项目在工具内有未保存的表格或多语言修改，工具会先保存对应内容，再运行项目自己的配置脚本。普通工程使用 gen.sh；tapcoloroasis 这类同时提供 gen_plus.sh 的工程会优先使用 gen_plus.sh，保持 JSON 配置格式。"),
                AppHelpBlock("导出框架表", text: "当前项目存在框架 Excel 表时，顶部额外显示“导出框架表”，使用 gen_framework.sh 和 luban_framework.conf；输出位置由项目脚本决定。框架导出前只保存框架数据目录中的编辑及当前框架多语言草稿，其他主表修改保留。在“框架多语言”中保存并导表也使用框架脚本。缺少有效脚本、配置或数据目录时，导出按钮禁用并提示原因。两种导出共享日志和停止功能，不能同时执行。"),
                AppHelpBlock("日志内容", bullets: [
                    "工程目录、配置目录、数据目录、脚本路径和执行目录。",
                    "检测到的 Luban Runtime；对于 net7.0 等旧版 Luban，必要时会显示本次导表启用的 .NET 兼容模式。",
                    "脚本标准输出和错误输出，包括 dotnet、Luban、权限和文件不存在等具体错误。",
                    "成功、停止或失败状态，以及失败时的退出代码。"
                ]),
                AppHelpBlock("常见失败", text: "tapcoloroasis 等旧版 Luban 工程会自动尝试使用兼容的较新 .NET Runtime；如果本机没有任何可用 Runtime，仍会把原始错误显示在日志中。工具不会自动修改工程生成文件，也不会启动 Unity。")
            ]
        ),
        AppHelpTopic(
            id: "settings",
            title: "设置与更新",
            icon: "gearshape",
            summary: "系统顶部菜单栏和窗口内设置入口都可以管理路径、翻译 API、版本说明和更新。",
            blocks: [
                AppHelpBlock("系统顶部菜单栏", bullets: [
                    "“表格工具”菜单包含选择 Project 目录、重新扫描工程、翻译 API 设置、版本与更新说明和检查更新。",
                    "系统“帮助”菜单中可以打开本帮助窗口，也可以使用 ⌘⇧?。",
                    "系统“设置表格工具…”入口提供翻译 API 设置，适合不打开多语言页签时修改 Key。"
                ]),
                AppHelpBlock("自动更新", text: "工具会在启动时和运行期间定期检查 GitHub 正式 Release。发现新版本后会显示版本号、Build 和更新说明，并在确认没有未保存内容或运行中任务时提供“安装并重启”。"),
                AppHelpBlock("更新后说明", text: "安装并重启后，工具会按旧版本到当前版本的范围读取所有正式 Release，把每个版本的功能新增和 Bug 修复整理成逐条说明并弹出一次。关闭后仍可从“版本与更新说明”打开本次条目。"),
                AppHelpBlock("当前版本", text: "当前版本号和 Build 可以在“版本与更新说明”窗口中查看。更新包来自项目的 GitHub Releases，安装前会校验 ZIP、应用标识、版本和签名。")
            ]
        ),
        AppHelpTopic(
            id: "troubleshooting",
            title: "常见问题",
            icon: "questionmark.circle",
            summary: "遇到工程识别、输入、刷新或更新问题时，可以先从这里排查。",
            blocks: [
                AppHelpBlock("找不到项目", text: "确认选择的是包含工程的 Project 根目录，而不是某个工程内部的 Config 或 LubanConfig 目录。工程必须有 gen.sh、同目录 luban.conf，并且 dataDir 指向实际存在的表格目录。"),
                AppHelpBlock("找不到语言表", text: "多语言工具在当前工程数据根目录及子目录中分别按准确文件名查找 TbLanguage.xlsx 和 TbFrameLanguage.xlsx，不会把框架或故事表误当成主表。新增框架表后点击“重新读取”即可更新选项。"),
                AppHelpBlock("表格显示不完整", bullets: [
                    "使用表格工具栏的缩放或“重置大小”。",
                    "通过“自适应”调整列宽和行高；极长文本可以在内容栏展开查看全文。",
                    "如果是对比表，确认当前选择的是对应工作表，而不是只看左侧文件差异列表。"
                ]),
                AppHelpBlock("更新后没有重启", text: "先退出当前运行的旧版本，再从“应用程序”或程序坞重新打开表格工具。安装过程不会强制结束正在运行的实例，以避免丢失未保存内容。")
            ]
        )
    ]
}

@MainActor
final class AppHelpViewModel: ObservableObject {
    @Published var selection = "start"
    @Published var query = ""
}

struct AppHelpView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = AppHelpViewModel()

    private var visibleTopics: [AppHelpTopic] {
        let normalized = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return AppHelpContent.topics }
        return AppHelpContent.topics.filter { topic in
            topic.title.localizedCaseInsensitiveContains(normalized)
                || topic.summary.localizedCaseInsensitiveContains(normalized)
                || topic.blocks.contains { block in
                    block.title.localizedCaseInsensitiveContains(normalized)
                        || (block.text?.localizedCaseInsensitiveContains(normalized) == true)
                        || block.bullets.contains { $0.localizedCaseInsensitiveContains(normalized) }
                }
        }
    }

    private var selectedTopic: AppHelpTopic? {
        visibleTopics.first { $0.id == model.selection } ?? visibleTopics.first
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selection) {
                Section("表格工具帮助") {
                    ForEach(visibleTopics) { topic in
                        Label(topic.title, systemImage: topic.icon)
                            .symbolRenderingMode(.hierarchical)
                            .tag(topic.id)
                    }
                }
            }
            .listStyle(.sidebar)
            .dectSoftScrollEdges(.vertical)
            .searchable(text: $model.query, placement: .sidebar, prompt: "搜索帮助")
            .navigationTitle("帮助")
        } detail: {
            if let topic = selectedTopic {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        HStack(alignment: .top, spacing: 14) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .fill(Color.accentColor.opacity(0.14))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                                            .strokeBorder(Color.accentColor.opacity(0.24), lineWidth: 0.75)
                                    )
                                Image(systemName: topic.icon)
                                    .font(.system(size: 24, weight: .semibold))
                                    .symbolRenderingMode(.hierarchical)
                                    .foregroundStyle(.tint)
                            }
                            .frame(width: 48, height: 48)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(topic.title)
                                    .font(.system(size: 24, weight: .bold))
                                Text(topic.summary)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        ForEach(topic.blocks) { block in
                            VStack(alignment: .leading, spacing: 10) {
                                Text(block.title)
                                    .font(.system(size: 15.5, weight: .semibold))
                                if let text = block.text {
                                    Text(text)
                                        .font(.body)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                ForEach(Array(block.bullets.enumerated()), id: \.offset) { _, bullet in
                                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                                        Circle().fill(Color.accentColor).frame(width: 5, height: 5)
                                        Text(bullet)
                                            .font(.body)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .dectGroupedCard(cornerRadius: 12, padding: 16)
                        }
                    }
                    .frame(maxWidth: 820, alignment: .leading)
                    .padding(30)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .dectSoftScrollEdges(.vertical)
                .background {
                    MacOSVibrantBackdrop(material: .underWindowBackground, blendingMode: .behindWindow)
                        .ignoresSafeArea()
                }
                .toolbar {
                    ToolbarItem(placement: .automatic) {
                        Button("关闭") { dismiss() }
                            .dectGlassButton(prominent: false)
                    }
                }
            } else {
                ContentUnavailableView("没有匹配的帮助内容", systemImage: "magnifyingglass", description: Text("尝试搜索其他关键词。"))
            }
        }
        .onChange(of: model.query) { _, _ in
            if selectedTopic == nil { model.selection = AppHelpContent.topics.first?.id ?? "start" }
        }
        .frame(minWidth: 900, minHeight: 620)
    }
}
