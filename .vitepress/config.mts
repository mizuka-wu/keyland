import { defineConfig } from 'vitepress'

// VitePress 的工程根就是仓库根,源文件在 docs/ —— 站点跟代码同一个 commit,不复制第二份。
// Pages 项目站的 base 是 /keyland/;本地想换个前面试 KEYLAND_DOCS_BASE。
const base = process.env.KEYLAND_DOCS_BASE ?? '/keyland/'
const repo = 'https://github.com/mizuka-wu/keyland'

// docs/ 是扁平的,页面就挂在站点根上(/getting-started.html)。文档页之间写相对链接
// (`backup.md`),这样在 GitHub 上读也跳得动,VitePress 重写成的还是同一个相对位置。
const pages = [
  ['getting-started', '开始用'],
  ['cli', '命令'],
  ['backup', '备份与恢复'],
  ['ssh-agent', '当 SSH agent 用'],
  ['infisical-compat', '兼容 infisical'],
  ['security-model', '安全模型'],
  ['roadmap', '路线图'],
] as const

const group = (text: string, names: string[]) => ({
  text,
  collapsed: false,
  items: names.map((n) => {
    const p = pages.find((x) => x[0] === n)!
    return { text: p[1], link: `/${p[0]}` }
  }),
})

export default defineConfig({
  lang: 'zh-CN',
  base,
  title: 'keyland',
  titleTemplate: ':title · keyland',
  description:
    'macOS 原生的 SSH 私钥 / token 保管器：值加密存在本机 SQLite，KEK 进登录钥匙串，并直接充当 OpenSSH 的 agent；顺带实现了 Infisical 的只读 wire 接口。',
  srcDir: 'docs',
  // DESIGN.md / RESEARCH.md 是给改代码的人看的，只在仓库里读，不进文档站。
  srcExclude: ['DESIGN.md', 'RESEARCH.md'],
  cleanUrls: false,
  lastUpdated: true,
  sitemap: { hostname: 'https://mizuka-wu.github.io' },
  head: [
    // head 里的路径 VitePress 不补 base,自己拼
    ['link', { rel: 'icon', type: 'image/svg+xml', href: `${base}keyland.svg` }],
    ['meta', { name: 'color-scheme', content: 'light dark' }],
  ],
  themeConfig: {
    logo: '/keyland.svg',
    nav: [
      { text: '首页', link: '/' },
      ...pages.map(([slug, text]) => ({ text, link: `/${slug}` })),
    ],
    sidebar: [
      group('上手', ['getting-started']),
      group('用法', ['cli', 'backup', 'ssh-agent', 'infisical-compat']),
      group('边界与计划', ['security-model', 'roadmap']),
    ],
    outline: { level: [2, 3], label: '本页' },
    // 界面里默认英文的那几处。键是 themeConfig 上的平铺字段(VPNavScreenAppearance 读
    // darkModeSwitchLabel,VPSwitchAppearance 读 darkMode/lightModeSwitchTitle);
    // 写成 `darkMode: {...}` 会被静默忽略 —— 构建不报错,界面上却还是 "Appearance"。
    skipToContentLabel: '跳到正文',
    sidebarMenuLabel: '目录',
    darkModeSwitchLabel: '主题',
    darkModeSwitchTitle: '切到深色',
    lightModeSwitchTitle: '切到浅色',
    returnToTopLabel: '回到页顶',
    lastUpdatedText: '最后更新',
    docFooter: { prev: '上一页', next: '下一页' },
    search: {
      provider: 'local',
      options: {
        translations: {
          button: { buttonText: '搜索', buttonAriaLabel: '搜索文档' },
          modal: {
            displayDetails: '显示所属页面',
            resetButtonTitle: '清空',
            backButtonTitle: '返回',
            noResultsText: '没有匹配的页面',
            // 页脚那几个键在 LocalSearchTranslations.modal.footer 上;写成 footerTipTitles 会被静默忽略
            footer: {
              selectText: '打开',
              selectKeyAriaLabel: '回车打开',
              navigateText: '选择',
              navigateUpKeyAriaLabel: '向上',
              navigateDownKeyAriaLabel: '向下',
              closeText: '关闭',
              closeKeyAriaLabel: 'esc 关闭',
            },
          },
        },
      },
    },
    notFound: {
      title: '这一页不存在',
      quote: '可能是页面改过名,也可能是这个版本还没写。从侧栏找,或者回首页。',
      linkText: '回首页',
      linkLabel: '回到首页',
    },
    socialLinks: [{ icon: 'github', link: repo }],
    footer: {
      message: 'MIT 许可。值留在你自己的机器上。',
      copyright: 'keyland · macOS 14+ · 零第三方 SwiftPM 依赖',
    },
  },
})
