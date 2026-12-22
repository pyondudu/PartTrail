import { defineConfig, loadEnv } from 'vite'
import vue from '@vitejs/plugin-vue'
import fs from 'node:fs'
import path from 'node:path'

// 同一份程式可建出多個站台：VITE_SITE=<站名> npm run build
// 各站的名稱與圖示放在 sites/<站名>/（site.json、app-icon.svg、icon-192.png、icon-512.png）
const site = process.env.VITE_SITE || 'main'
const siteDir = path.resolve(__dirname, 'sites', site)
const cfg = JSON.parse(fs.readFileSync(path.join(siteDir, 'site.json'), 'utf8'))
// 每次建置的版本號；同時寫進程式與 version.json，App 比對兩者就知道有沒有新版
const BUILD_ID = new Date().toISOString()

// site.json 的 theme 覆蓋 style.css 的色彩變數；用 [data-site] 提高權重
function themeStyle() {
  if (!cfg.theme) return ''
  const vars = (o) => Object.entries(o || {}).map(([k, v]) => `${k}:${v}`).join(';')
  const sel = `:root[data-site="${site}"]`
  return `<style>${sel}{${vars(cfg.theme.light)}}@media (prefers-color-scheme: dark){${sel}{${vars(cfg.theme.dark)}}}</style>\n  `
}

// 正式版的 CSP：只能執行本站程式、只能連本站與 Supabase（GitHub Pages 不能設 header，改用 meta）
// 開發模式不加，否則會擋掉 Vite 的熱更新
function cspMeta(supabaseUrl) {
  const api = supabaseUrl ? new URL(supabaseUrl).origin : ''
  const csp = [
    "default-src 'self'", "script-src 'self'", "style-src 'self' 'unsafe-inline'",
    `img-src 'self' blob: data: ${api}`.trim(),
    `connect-src 'self' ${api} ${api.replace(/^http/, 'ws')}`.trim(),
    "object-src 'none'", "base-uri 'self'", "form-action 'self'",
  ].join('; ')
  return `<meta http-equiv="Content-Security-Policy" content="${csp}" />`
}

function siteFiles() {
  const files = {
    'manifest.webmanifest': JSON.stringify({
      name: cfg.title, short_name: cfg.name, start_url: './', scope: './', display: 'standalone',
      background_color: '#faf9f5', theme_color: cfg.themeColor,
      icons: [
        { src: 'app-icon.svg', sizes: 'any', type: 'image/svg+xml' },
        { src: 'icon-192.png', sizes: '192x192', type: 'image/png' },
        { src: 'icon-512.png', sizes: '512x512', type: 'image/png' },
      ],
    }, null, 2),
    'version.json': JSON.stringify({ build: BUILD_ID }),
  }
  for (const f of fs.readdirSync(siteDir)) if (f !== 'site.json') files[f] = fs.readFileSync(path.join(siteDir, f))
  return files
}

function sitePlugin(csp) {
  return {
    name: 'parttrail-site',
    transformIndexHtml: (html) => html.replaceAll('%SITE_TITLE%', cfg.title).replaceAll('%SITE_THEME%', cfg.themeColor)
      .replace('<html ', `<html data-site="${site}" `).replace('</head>', `${themeStyle()}</head>`)
      .replace('<meta charset="UTF-8" />', (m) => (csp ? `${m}\n    ${csp}` : m)),
    configureServer(server) {
      server.middlewares.use((req, res, next) => {
        const body = siteFiles()[req.url.split('?')[0].replace(/^\//, '')]
        if (!body) return next()
        res.setHeader('Content-Type', req.url.includes('.svg') ? 'image/svg+xml' : req.url.includes('.png') ? 'image/png' : req.url.includes('.json') ? 'application/json' : 'application/manifest+json')
        res.end(body)
      })
    },
    generateBundle() {
      for (const [fileName, source] of Object.entries(siteFiles())) this.emitFile({ type: 'asset', fileName, source })
    },
  }
}

// base 設為相對路徑，部署到 GitHub Pages 子目錄或 Netlify 皆可
export default defineConfig(({ command, mode }) => ({
  base: './',
  define: { __SITE_NAME__: JSON.stringify(cfg.name), __SITE_TAGLINE__: JSON.stringify(cfg.title.replace(cfg.name, '').trim()), __BUILD_ID__: JSON.stringify(BUILD_ID) },
  plugins: [vue(), sitePlugin(command === 'build' && cspMeta(loadEnv(mode, __dirname, 'VITE_').VITE_SUPABASE_URL))],
}))
