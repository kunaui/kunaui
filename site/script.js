// The Chinese HTML supplies the default catalog, including content for readers without JavaScript.
const languageCatalog = {
  zh: {
    lang: 'zh-CN',
    toggle: 'EN',
    menuOpen: '打开菜单',
    menuClose: '关闭菜单',
    splitAlt: 'Kunaui 分屏工作区同时显示反汇编、伪代码和十六进制视图',
    resultAlt: 'near_leaf 应用补丁后，左侧显示 mov、ret 和 NOP，右侧重新反编译为 return 1;',
    analysisAlt: 'Kunaui 反汇编视图列出每条指令及其地址',
    hexAlt: 'Kunaui 十六进制视图按地址显示原始字节',
    projectsAlt: 'Kunaui 同时打开 baseline.kdb 和 candidate.kdb 两个项目标签，当前显示 candidate.kdb 的 wide_zero 函数',
    copied: '已复制',
    copyFailed: '复制失败'
  },
  en: {
    lang: 'en',
    toggle: '中',
    switchLanguage: 'Switch to Chinese',
    title: 'Kunaui · Edit pseudocode to patch ARM64 binaries',
    description: 'Change one line or rewrite a function in Kunaui. Preview ARM64 assembly, decompile the patched code and export a copy of an Android ELF64 or unencrypted iOS Mach-O binary.',
    summary: 'Edit pseudocode, preview ARM64 instructions and decompile the patched machine code. Export a copy and keep the original intact.',
    patchNav: 'Patching',
    locale: 'en_US',
    alternateLocale: 'zh_CN',
    skip: 'Skip to main content',
    home: 'Kunaui home',
    nav: 'Main navigation',
    mobileNav: 'Mobile navigation',
    menuOpen: 'Open menu',
    menuClose: 'Close menu',
    overview: 'Overview',
    workspace: 'Workspace',
    quickstart: 'Quick start',
    faq: 'FAQ',
    download: 'Download Kunaui',
    about: 'Native desktop binary analysis built with nanoui.',

    eyebrow: 'Android and iOS · ARM64 binaries',
    heroTitle: 'Edit pseudocode.',
    heroAccent: 'Patch the binary.',
    heroText: 'Change a return value or rewrite a whole function in Kunaui. Preview the ARM64 assembly, apply the patch and check the new decompilation.',
    viewPatch: 'See an example',
    supported: 'Runs on',
    guide: 'User guide',
    pseudoDiff: 'Pseudocode diff',
    generated: 'Compiler output',
    inPlace: 'In place',
    patchKicker: 'Worked example · leaf.so',
    tagline: 'Change one return value.',
    taglineEnd: 'Watch the branch disappear.',
    fullImage: 'Open full screenshot',
    patchTabs: 'Patch screenshots',
    editStep: 'Press F5 to open pseudocode. Use Alt+E for one line or Alt+Shift+E for the whole function. Here we return 1 instead of v1.',
    previewTitle: 'Preview the assembly',
    previewText: 'Press Ctrl+Enter in the function editor. The compiler drops the unused branch. The new instructions take 8 bytes and NOPs fill the remaining 20.',
    previewAlt: 'Kunaui shows near_leaf returning 1 and the resulting mov w0, #1 and ret instructions',
    resultTitle: 'Decompile again',
    resultText: 'After you apply the patch, F5 decompiles the new machine code automatically. Compare the single return statement with the assembly on the left.',
    resultAlt: 'Patched near_leaf with mov, ret and NOPs on the left and a single return statement on the right',
    exportStep: 'Kunaui saves patches in the database with undo and redo. Press Ctrl+P to export a copy and keep the original file intact.',
    growthKicker: 'Automatic expansion',
    growthTitle: 'What if the new code is longer?',
    growthText: 'If the new instructions need more than the 28 bytes in this example, name the segment when prompted. Kunaui places the code in an executable segment and generates the branches. Check their targets in the assembly preview before applying the patch.',
    growthInline: 'Local edit',
    growthInlineText: 'Execution branches to the new code, then jumps back to the first instruction after the replaced block.',
    growthWhole: 'Whole function',
    growthWholeText: 'The original entry point branches to the new function body, which returns directly to the caller.',
    overviewKicker: 'Reverse engineering',
    overviewTitle: 'Trace an instruction back to its caller',
    overviewText: 'Find the entry point, follow the calls it makes and check your interpretation against the original bytes.',
    syncTitle: 'Keep views in sync',
    syncText: 'Group panes together. When you jump to an address, the disassembly, pseudocode, graph and hex views in that group follow.',
    traceTitle: 'Trace references',
    traceText: 'Follow references and call paths to find callers. Inspect jump tables and see where each variable appears.',
    aiTitle: 'Choose what AI sees',
    aiText: 'Preview the code or functions you attach to a question. Review each suggestion before deciding whether to apply it.',

    workspaceKicker: 'Workspace preview',
    workspaceTitle: 'Inspect code in split views and compare versions in tabs',
    workspaceNote: 'Screenshots from Kunaui’s offscreen preview.',
    stageNav: 'Workspace screenshots',
    splitTitle: 'Split workspace',
    splitText: 'See disassembly, pseudocode and hex side by side',
    splitAlt: 'Kunaui shows disassembly, pseudocode and hex panes together in a split workspace',
    analysisTitle: 'Disassembly view',
    analysisText: 'Inspect instructions by address',
    analysisAlt: 'Kunaui lists instructions alongside their addresses in the disassembly view',
    hexTitle: 'Hex view',
    hexText: 'Check the raw bytes at an address',
    hexAlt: 'Kunaui displays the raw bytes at each address in the hex view',
    projectsTitle: 'Project tabs',
    projectsText: 'Switch between two versions in one window',
    projectsAlt: 'Kunaui has baseline.kdb and candidate.kdb open in tabs, with wide_zero visible in candidate.kdb',
    mcpKicker: 'MCP connection',
    mcpTitle: 'Ask AI to compare functions across versions',
    mcpSetup: 'Press Ctrl+Alt+Shift+M and start the service with the default name main. Use this command in your MCP client to connect to the visible .kdb without specifying a file path.',
    copyMcp: 'Copy MCP connection command',
    projectTabsHeading: 'One window, multiple projects',
    projectTabsBody: 'Press Ctrl+Shift+N for a new tab, then Ctrl+O to open another .kdb. Each project keeps its own navigation history, annotations and AI conversations.',
    comparisonHeading: 'Read-only access to other tabs',
    comparisonBody: 'Ask AI which functions moved, then check the disassembly in both versions. The MCP client can query cached analysis in other tabs without switching your view or editing those projects.',

    downloadSteps: 'Sign in to GitHub and open the latest successful Desktop run on main. Under Artifacts at the bottom of the summary, download the ZIP for your computer.',
    openBuilds: 'View builds on GitHub Actions',
    expiry: 'No builds available or the download expired?',
    source: 'Build from source',
    choosePackage: 'Choose your OS and processor',
    unpack: 'Extract the ZIP. On Linux and macOS, unpack the .tar.gz inside and launch bin/kunaui or Kunaui.app. On Windows, run bin/kunaui.exe.',
    installGuide: 'System requirements and installation',
    copyClone: 'Copy clone commands',
    quickTitle: 'Build Kunaui from source',
    quickText: 'Clone or unpack the Kunaui repository. It includes the Kuna engine source and processor specifications. These steps cover Linux.',
    repoLink: 'View Kunaui source',
    toolsTitle: 'Prepare the toolchain',
    toolsText: 'Install Zig 0.17.1, Rust 1.90 or later, Cargo, Git, sh, find, a C toolchain and development files for libcurl and SQLite 3.37 or later. The app requires GTK 3 or 4.',
    buildTitle: 'Build the app',
    buildText: 'Run this command from the repository root. The first build downloads nanoui and Cargo dependencies and generates processor specifications.',
    launchTitle: 'Open a binary',
    launchText: 'Replace app.bin with the path to your file. You can also pass a .kdb database path to resume your analysis.',
    copyBuild: 'Copy build command',
    copyLaunch: 'Copy launch command',
    copy: 'Copy',
    copied: 'Copied',
    copyFailed: 'Copy failed',

    faqTitle: 'Patches, builds and privacy',
    formatQuestion: 'Which binaries support pseudocode editing?',
    formatAnswer: 'Kunaui supports ARM64 binaries in Android ELF64 and unencrypted iOS Mach-O format. Install Clang locally to compile whole functions. Check inferred types and signatures and add declarations as needed. You may need to sign the exported binary separately.',
    spaceQuestion: 'What if the new code needs more space?',
    spaceAnswer: 'Patches that fit in place need no segment name. NOPs fill any spare space. If the instructions need more room, enter a segment name. Kunaui places the code in an executable segment and branches to it from the original location. The preview explains if the file layout or branch range prevents safe expansion.',
    kunaQuestion: 'Do I need to download Kuna separately?',
    kunaAnswer: 'No. The Kunaui repository includes the Kuna engine source, SLEIGH processor specifications and test fixtures.',
    networkQuestion: 'Does the first build need an internet connection?',
    networkAnswer: 'Yes. The first build downloads nanoui and Cargo dependencies. Later builds can reuse local copies.',
    localQuestion: 'Can I use Kunaui without an AI service?',
    localAnswer: 'Yes. Disassembly, pseudocode, control flow graphs and reference analysis run locally. Optional AI chat can use a local or remote service.',
    chatQuestion: 'What does AI chat send?',
    chatAnswer: 'By default, the configured service receives your question and up to four recent exchanges, which may include code you sent earlier. It may also receive attached selections, functions, analysis scope and tool results.',
    layoutQuestion: 'Can I restore my workspace layout?',
    layoutAnswer: 'Yes. Save the layout, sync groups and edit history in a .kdb file. Reopen the database to pick up where you left off.',
    editQuestion: 'Why does the decompiled code differ from my draft?',
    editAnswer: 'F5 decompiles the patched machine code. The compiler may have removed unused variables and branches. Press Alt+Shift+E to reopen your saved draft. Decompilation requires the original file.',
    finalKicker: 'Start analyzing',
    finalTitle: 'Open your first binary',
    footerDownload: 'Download',
    footerNav: 'Footer navigation',
    footerBuild: 'Build',
    privacy: 'Privacy',
    license: 'License',
    copyright: '© 2026 Kunaui contributors',
    licenseText: 'Kunaui uses AGPL 3.0 · Kuna uses Apache 2.0',

    back: 'Back to home',
    errorTitle: 'Page not found · Kunaui',
    errorDescription: 'The requested Kunaui page could not be found.',
    errorHeading: 'Page not found',
    errorCopy: 'Check the address or return to the Kunaui homepage.',
    privacyTitle: 'Website privacy · Kunaui',
    privacyDescription: 'How the Kunaui website handles language preferences, clipboard access and requests to hosting and external sites.',
    privacyHeading: 'Website privacy',
    privacyIntro: 'This page covers the Kunaui website. For details about AI chat in the desktop app, see the FAQ.',
    languageQuestion: 'How does the site remember my language?',
    languageAnswer: 'The site uses your browser language until you choose a language. Your choice is saved as kunaui-language in local storage when available. Clear site data in your browser to remove it.',
    clipboardQuestion: 'When does the site use the clipboard?',
    clipboardAnswer: 'When you press Copy, the page asks your browser to write the displayed command to the clipboard. The page does not read the clipboard.',
    hostingQuestion: 'Where do page requests go?',
    hostingAnswer: 'Your browser requests pages, fonts, scripts and images from the site host. The host receives request details such as your IP address. Following an external link sends a request to the destination site.',
    appFaq: 'Desktop app FAQ'
  }
}

// Bind the direct text node so changing a label preserves icons, line breaks and nested labels.
const bindings = []
function bind(key, node) {
  languageCatalog.zh[key] = node.nodeValue.trim()
  bindings.push({ key, node })
}
for (const element of document.querySelectorAll('[data-i18n]')) {
  const node = element.getAttributeNode('content') ||
    Array.from(element.childNodes).find(child => child.nodeType === Node.TEXT_NODE && child.nodeValue.trim())
  bind(element.dataset.i18n, node)
}
for (const element of document.querySelectorAll('[data-label]')) {
  bind(element.dataset.label, element.getAttributeNode('aria-label'))
}

const storageKey = 'kunaui-language'
function preferredLanguage() {
  try {
    const saved = localStorage.getItem(storageKey)
    if (saved === 'zh' || saved === 'en') return saved
  } catch {
    // Storage can be disabled by browser privacy settings.
  }
  return navigator.language.toLowerCase().startsWith('zh') ? 'zh' : 'en'
}

const languageToggle = document.querySelector('[data-language-toggle]')
const menuToggle = document.querySelector('[data-menu-toggle]')
const mobileMenu = document.querySelector('[data-mobile-menu]')
const galleries = document.querySelectorAll('.workspace-stage')
const schema = document.querySelector('script[type="application/ld+json"]')
const software = schema && JSON.parse(schema.textContent)
let current

// Resolve against the deployed project directory, including when hosted under a subpath.
for (const meta of document.querySelectorAll('meta[property="og:url"], meta[property="og:image"], meta[name="twitter:image"]')) {
  meta.content = new URL(meta.content, document.baseURI).href
}

function applyLanguage(language) {
  current = languageCatalog[language]
  document.documentElement.lang = current.lang
  languageToggle.textContent = current.toggle
  for (const { key, node } of bindings) node.nodeValue = current[key]
  for (const link of document.querySelectorAll('[data-guide]')) {
    link.href = `https://github.com/kunaui/kunaui/blob/main/${language === 'en' ? 'README.en.md' : 'README.md'}`
  }
  if (schema) {
    software.description = current.summary
    schema.textContent = JSON.stringify(software)
  }
  if (mobileMenu) updateMenuLabel()
  for (const gallery of galleries) updateStageText(gallery, gallery.querySelector('[aria-selected="true"]'))
  for (const line of document.querySelectorAll('[data-tagline] > span')) {
    if (!('Segmenter' in Intl)) break
    const text = current[line.dataset.i18n]
    const words = new Intl.Segmenter(language, { granularity: 'word' }).segment(text)
    line.replaceChildren(...Array.from(words, ({ segment, index }) => {
      const word = document.createElement('span')
      word.textContent = segment
      word.style.transitionDelay = `${index * (language === 'zh' ? 60 : 20)}ms`
      return word
    }))
  }
  for (const button of document.querySelectorAll('[data-copy][data-status]')) updateCopyStatus(button)
}

languageToggle.addEventListener('click', () => {
  const language = current === languageCatalog.zh ? 'en' : 'zh'
  applyLanguage(language)
  try {
    localStorage.setItem(storageKey, language)
  } catch {
    // The selected language still applies to the current page.
  }
})

function updateMenuLabel() {
  menuToggle.setAttribute('aria-label', mobileMenu.inert ? current.menuOpen : current.menuClose)
}

if (mobileMenu) {
  const background = document.querySelectorAll('main, footer, .skip-link')
  function setMenu(open) {
    mobileMenu.inert = !open
    mobileMenu.classList.toggle('is-open', open)
    mobileMenu.setAttribute('aria-hidden', String(!open))
    menuToggle.classList.toggle('is-open', open)
    menuToggle.setAttribute('aria-expanded', String(open))
    for (const element of background) element.inert = open
    updateMenuLabel()
  }
  menuToggle.addEventListener('click', () => setMenu(mobileMenu.inert))
  for (const link of document.querySelectorAll('a[href^="#"]')) {
    link.addEventListener('click', () => setMenu(false))
  }
  document.addEventListener('keydown', event => {
    if (event.key === 'Escape' && !mobileMenu.inert) {
      setMenu(false)
      menuToggle.focus()
    }
  })
  window.addEventListener('resize', () => {
    if (!mobileMenu.inert && !menuToggle.getClientRects().length) setMenu(false)
  })
  function markLocation() {
    for (const link of document.querySelectorAll('.desktop-nav a, .mobile-menu nav a')) {
      if (link.hash === location.hash) link.setAttribute('aria-current', 'location')
      else link.removeAttribute('aria-current')
    }
  }
  markLocation()
  window.addEventListener('hashchange', markLocation)
}

const header = document.querySelector('[data-header]')
const updateHeader = () => header.classList.toggle('is-scrolled', window.scrollY > 20)
updateHeader()
window.addEventListener('scroll', updateHeader, { passive: true })

function updateStageText(gallery, tab) {
  gallery.querySelector('[data-stage-label]').textContent = tab.querySelector('strong').textContent
  gallery.querySelector('[data-stage-image]').alt = current[tab.dataset.alt]
  const detail = gallery.querySelector('[data-patch-detail]')
  if (detail) detail.textContent = tab.querySelector('small').textContent
}

for (const gallery of galleries) {
  const tabs = [...gallery.querySelectorAll('[data-stage]')]
  const image = gallery.querySelector('[data-stage-image]')
  const fullImage = image.closest('a')
  const count = gallery.querySelector('[data-stage-count]')
  const number = value => String(value).padStart(2, '0')
  function selectStage(tab) {
    for (const candidate of tabs) {
      const selected = candidate === tab
      candidate.classList.toggle('is-active', selected)
      candidate.setAttribute('aria-selected', String(selected))
      candidate.tabIndex = selected ? 0 : -1
    }
    gallery.querySelector('[role="tabpanel"]').setAttribute('aria-labelledby', tab.id)
    if (count) count.textContent = `${number(tabs.indexOf(tab) + 1)} / ${number(tabs.length)}`
    image.src = tab.dataset.image
    if (fullImage) fullImage.href = tab.dataset.image
    updateStageText(gallery, tab)
  }
  tabs.forEach((tab, index) => {
    tab.addEventListener('click', () => selectStage(tab))
    tab.addEventListener('keydown', event => {
      let next
      switch (event.key) {
        case 'Home': next = 0; break
        case 'End': next = tabs.length - 1; break
        case 'ArrowLeft': case 'ArrowUp': next = (index + tabs.length - 1) % tabs.length; break
        case 'ArrowRight': case 'ArrowDown': next = (index + 1) % tabs.length; break
        default: return
      }
      event.preventDefault()
      tabs[next].focus()
      selectStage(tabs[next])
    })
  })
}

function updateCopyStatus(button) {
  const status = button.dataset.status
  button.querySelector('span').firstChild.nodeValue = current[status || 'copy']
  button.setAttribute('aria-label', current[status || button.dataset.label])
}

for (const button of document.querySelectorAll('[data-copy]')) {
  let reset
  button.addEventListener('click', async () => {
    try {
      await navigator.clipboard.writeText(button.dataset.copy)
      button.dataset.status = 'copied'
    } catch {
      button.dataset.status = 'copyFailed'
    }
    updateCopyStatus(button)
    clearTimeout(reset)
    reset = setTimeout(() => {
      delete button.dataset.status
      updateCopyStatus(button)
    }, 1600)
  })
}

applyLanguage(preferredLanguage())

const sections = document.querySelectorAll('[data-reveal]')
if (matchMedia('(prefers-reduced-motion: reduce)').matches || !('IntersectionObserver' in window)) {
  for (const section of sections) section.classList.add('is-visible')
} else if (sections.length) {
  const observer = new IntersectionObserver(entries => {
    for (const entry of entries) {
      if (!entry.isIntersecting) continue
      entry.target.classList.add('is-visible')
      observer.unobserve(entry.target)
    }
  })
  for (const section of sections) {
    section.classList.add('reveal-ready')
    observer.observe(section)
  }
}
