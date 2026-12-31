// The Chinese HTML supplies the default catalog, including content for readers without JavaScript.
const languageCatalog = {
  zh: {
    lang: 'zh-CN',
    toggle: 'EN',
    menuOpen: '打开菜单',
    menuClose: '关闭菜单',
    analysisAlt: 'Kunaui 反汇编视图列出每条指令及其地址',
    hexAlt: 'Kunaui 十六进制视图按地址显示原始字节',
    copied: '已复制',
    copyFailed: '复制失败'
  },
  en: {
    lang: 'en',
    toggle: '中',
    switchLanguage: 'Switch to Chinese',
    title: 'Kunaui · Native desktop binary analysis',
    description: 'Download Kunaui for Linux, macOS or Windows, or build it from source. Compare disassembly, pseudocode, control flow and raw bytes by address.',
    summary: 'Compare disassembly, pseudocode, control flow and raw bytes at the same address on Linux, macOS and Windows.',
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

    eyebrow: 'Native binary analysis',
    heroTitle: 'Read the logic',
    heroAccent: 'in machine code.',
    heroText: 'Select an address in Kunaui to see the matching disassembly, pseudocode, control flow graph and raw bytes together.',
    viewWorkspace: 'View workspace',
    supported: 'Supports',
    guide: 'User guide',
    heroArt: 'Kunaui highlights matching disassembly and pseudocode for the joined function',
    analysis: 'Analysis / joined',
    functions: 'FUNCTIONS',
    disassembly: 'DISASSEMBLY',
    pseudocode: 'PSEUDOCODE',
    syncGroup: 'Sync group A',
    views: '3 views',
    bytes: '44 bytes',
    caption: 'One function in two views',
    taglineKicker: 'Synchronized panes',
    tagline: 'Select an instruction.',
    taglineEnd: 'Compare its pseudocode and bytes.',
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
    workspaceTitle: 'Compare views at one address',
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

    faqTitle: 'Builds, data and privacy',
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
    editQuestion: 'Can I decompile a function again after editing its pseudocode?',
    editAnswer: 'Yes. You need the original file to decompile again. You can still edit annotations and review or undo changes offline.',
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
const stageImage = document.querySelector('[data-stage-image]')
const stageLabel = document.querySelector('[data-stage-label]')
const stageTabs = [...document.querySelectorAll('[data-stage]')]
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
  if (stageImage) updateStageText(document.querySelector('[data-stage][aria-selected="true"]'))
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

function updateStageText(tab) {
  stageLabel.textContent = tab.querySelector('strong').textContent
  stageImage.alt = current[tab.dataset.alt]
}

function selectStage(tab) {
  for (const candidate of stageTabs) {
    const selected = candidate === tab
    candidate.classList.toggle('is-active', selected)
    candidate.setAttribute('aria-selected', String(selected))
    candidate.tabIndex = selected ? 0 : -1
  }
  document.getElementById('stage-panel').setAttribute('aria-labelledby', tab.id)
  const number = value => String(value).padStart(2, '0')
  document.querySelector('[data-stage-count]').textContent = `${number(Number(tab.dataset.stage) + 1)} / ${number(stageTabs.length)}`
  stageImage.src = tab.dataset.image
  updateStageText(tab)
}

stageTabs.forEach((tab, index) => {
  tab.addEventListener('click', () => selectStage(tab))
  tab.addEventListener('keydown', event => {
    let next
    switch (event.key) {
      case 'Home': next = 0; break
      case 'End': next = stageTabs.length - 1; break
      case 'ArrowLeft': case 'ArrowUp': next = (index + stageTabs.length - 1) % stageTabs.length; break
      case 'ArrowRight': case 'ArrowDown': next = (index + 1) % stageTabs.length; break
      default: return
    }
    event.preventDefault()
    stageTabs[next].focus()
    selectStage(stageTabs[next])
  })
})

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
