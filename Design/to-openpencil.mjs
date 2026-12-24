// node to-openpencil.mjs out.fig "Page name=file.html" ...   One page per HTML file, as editable layers.
import { readFile } from 'node:fs/promises'
import { resolve } from 'node:path'
import { homedir } from 'node:os'
import { pathToFileURL } from 'node:url'
const NM = homedir() + '/Library/Application Support/CodexBrowser/design-tools/node_modules/@open-pencil'
const mod = p => import(pathToFileURL(`${NM}/${p}`).href)
const { readHTMLDocument } = await mod('core/dist/io/formats/html/import.js')
const { cloneNodeProps } = await mod('scene-graph/dist/copy.js')
const { writeFigDocument } = await mod('cli/dist/tool-data-VdLJB8DH.mjs')
const [out, ...pages] = process.argv.slice(2)
let master
for (const p of pages) {
  const [pageName, file] = p.split('=')
  const { graph } = await readHTMLDocument(await readFile(file, 'utf8'), { baseURL: pathToFileURL(resolve(file)).href, pageName })
  if (!master) { master = graph; continue }
  for (const [h, b] of graph.images) if (!master.images.has(h)) master.images.set(h, b)
  const page = master.addPage(pageName)
  const copy = (id, parent) => {
    const n = graph.getNode(id), props = cloneNodeProps(n, null)
    if (props.source) props.source = { ...props.source, id: null, orderKey: null }
    props.status = null
    const c = master.createNode(n.type, parent, props)
    for (const k of n.childIds) copy(k, c.id)
  }
  for (const c of graph.getPages()[0].childIds) copy(c, page.id)
}
await writeFigDocument(master, resolve(out))
console.log(master.getPages().map(p => p.name))
