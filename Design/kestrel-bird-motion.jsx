import React, { useEffect, useRef, useState } from 'react'
import { makeBird } from './bird.js'
import { bird, sky, grass, serif } from './assets.js'
import './kestrel-bird-motion.css'

const STATES = [
  ['ready', 'Ready', 'It glides and looks around. Now and then, a few beats.'],
  ['listening', 'Listening', 'It hovers. Your voice drives the wings, and the head stays still.'],
  ['working', 'Working', 'The wings fold and it dives. It flicks its wings on every step.'],
  ['done', 'Done', 'It opens its wings and tail to brake, then goes back to gliding.'],
]
const STEPS = ['Opening Settings', 'Opening Display', 'Choosing Dark']
const POSE = {
  ready: { x: 197, y: 372, width: 610, angle: 0, fold: 0, lift: .1, tail: 0, head: 0, flap: 0 },
  listening: { x: 197, y: 440, width: 500, angle: -.04, fold: .12, lift: .1, tail: .4, head: .16, flap: .66 },
  working: { x: 214, y: 340, width: 470, angle: 2.2, fold: 1.02, lift: 0, tail: -.28, head: 0, flap: 0 },
  gone: { x: 330, y: 1150, width: 420, angle: 2.3, fold: 1.05, lift: 0, tail: -.28, head: 0, flap: 0 },
  done: { x: 197, y: 392, width: 590, angle: -.1, fold: 0, lift: .62, tail: .6, head: 0, flap: .25 },
}
const calm = () => matchMedia('(prefers-reduced-motion: reduce)').matches

export default function App() {
  const [state, setState] = useState('ready'), [inside, setInside] = useState(false), [step, setStep] = useState(0), [heard, setHeard] = useState(0), [icons, setIcons] = useState(null), [playing, setPlaying] = useState(false), [secs, setSecs] = useState(0)
  const birdAt = useRef(), dotsAt = useRef(), grassAt = useRef(), want = useRef('ready'), kick = useRef(0), timers = useRef([]), jump = useRef(null)
  const clear = () => { timers.current.forEach(clearTimeout); timers.current = [] }
  const later = (s, f) => timers.current.push(setTimeout(f, s * 1000))
  const go = name => { want.current = name; if (name !== 'gone') setState(name) }

  const words = 'Turn on dark mode'.split(' ')
  function show(name) {
    clear(); setPlaying(false); setInside(false); setStep(0); setHeard(0); setSecs(0); go(name)
    if (name === 'listening') { words.forEach((_, i) => later(.7 + i * .32, () => setHeard(i + 1))); [1, 2, 3, 4, 5, 6, 7, 8].forEach(s => later(s, () => setSecs(s))) }
    if (name === 'working') STEPS.forEach((_, i) => later(i * 1.7, () => { setStep(i); if (i) kick.current = 1 }))
    if (name === 'done') later(1.7, () => { want.current = 'ready' })
  }
  function play() {
    show('ready'); setPlaying(true)
    later(.9, () => { go('listening'); words.forEach((_, i) => later(.6 + i * .3, () => setHeard(i + 1))); later(1, () => setSecs(1)); later(2, () => setSecs(2)) })
    later(3.6, () => go('working')); later(4.05, () => { want.current = 'gone' })
    later(4.75, () => { setInside(true); setStep(0) }); later(5.9, () => setStep(1)); later(7.1, () => setStep(2)); later(8, () => setStep(3))
    later(9.6, () => { jump.current = { x: 60, y: -220, angle: .9, fold: .9 }; setInside(false); go('done') })
    later(11.4, () => { want.current = 'ready' }); later(13, () => { setState('ready'); setPlaying(false) })
  }

  useEffect(() => {
    let alive = true, frame, im = new Image(); im.src = bird
    im.decode().then(() => {
      if (!alive) return
      const small = pose => { const c = document.createElement('canvas'); makeBird(c, im)({ x: 50, y: 50, w: 100, h: 100, dpr: 1, ...pose }); const o = document.createElement('canvas'); o.width = o.height = 100; const g = o.getContext('2d'); g.filter = 'brightness(1.9) saturate(1.2)'; g.drawImage(c, 0, 0); return o.toDataURL() }
      setIcons({ listen: small({ width: 128, y: 44, fold: .45 }), dive: small({ width: 172, x: 50, y: 48, angle: 2.2, fold: 1.1, tail: -.28 }), flick: small({ width: 150, x: 50, y: 46, angle: 2.2, fold: .75 }) })
      const draw = makeBird(birdAt.current, im), g = dotsAt.current.getContext('2d'), dpr = Math.min(2, devicePixelRatio || 1)
      dotsAt.current.width = 393 * dpr; dotsAt.current.height = 852 * dpr
      const now = { ...POSE.ready }, speed = {}, keys = Object.keys(now); let last = 0, phase = 0, t = 0, run = 0, trail = 0, voice = 0
      const tick = ms => {
        frame = requestAnimationFrame(tick); if (document.hidden) return
        const dt = Math.min(.1, (ms - last) / 1000 || .016); last = ms; t += dt
        const name = want.current, goal = POSE[name], still = calm(), dive = name === 'working' || name === 'gone'
        if (jump.current) { Object.assign(now, jump.current); keys.forEach(k => speed[k] = 0); jump.current = null }
        const stiff = { ready: 26, listening: 60, working: 95, gone: 44, done: 60 }[name], damp = 2 * Math.sqrt(stiff) * (name === 'done' ? .72 : .9)
        kick.current = Math.max(0, kick.current - dt * 3.2)
        for (const k of keys) { let to = goal[k]; if (k === 'fold' && dive) to -= kick.current * .75; if (still) { now[k] = to; continue } for (let n = 0; n < 8; n++) { speed[k] = (speed[k] || 0) + ((to - now[k]) * stiff - (speed[k] || 0) * damp) * dt / 8; now[k] += speed[k] * dt / 8 } }
        // Stands in for the microphone: words with gaps between them.
        voice += ((name === 'listening' ? Math.max(0, Math.sin(t * 6.1) * .6 + Math.sin(t * 2.3) * .5) : 0) - voice) * Math.min(1, dt * 12)
        const burst = name === 'ready' ? Math.max(0, Math.sin(((t % 5.2) - 3.2) / 1.5 * Math.PI)) * (t % 5.2 > 3.2 && t % 5.2 < 4.7 ? 1 : 0) : 0
        phase += dt * (name === 'listening' ? 13 + voice * 5 : name === 'done' ? 13 : 11.5)
        const flap = still ? 0 : now.flap * (name === 'listening' ? .8 + voice * .8 : 1) + burst * .75
        const breeze = still || dive ? 0 : 1
        draw({ w: 393, h: 852, dpr, ...now, flap, phase, bob: -Math.sin(phase - .5) * flap * 26,
          lift: now.lift + breeze * Math.sin(t * .9) * .07 + (dive ? Math.sin(t * 34) * .02 : 0),
          angle: now.angle + breeze * Math.sin(t * .55) * .03,
          y: now.y + breeze * Math.sin(t * .7) * 5, x: now.x + breeze * Math.sin(t * .43) * 5,
          twist: breeze * Math.sin(t * .8 + 1) * .1, head: now.head + (name === 'ready' && !still ? Math.sin(t * .6) * .07 : 0), look: 0 })
        // The poster's dotted trail, left where the bird has been.
        trail += ((dive ? 1 : 0) - trail) * Math.min(1, dt * 7); run += dt * 420
        g.setTransform(dpr, 0, 0, dpr, 0, 0); g.clearRect(0, 0, 393, 852)
        if (trail > .02) { const a = now.angle - 1.31, dx = Math.cos(a), dy = Math.sin(a); g.fillStyle = '#fff'
          for (let i = 0; i < 46; i++) { const back = 40 + i * 9 + (still ? 0 : run % 9) ; for (let j = -5; j <= 5; j++) { const o = trail * .8 * Math.max(0, 1 - back / 430) * (1 - Math.abs(j) / 8); if (o < .03) continue
            g.globalAlpha = o; g.beginPath(); g.arc(now.x - dx * back - dy * j * 8, now.y - dy * back + dx * j * 8, 1.7 * (1 - back / 620), 0, 7); g.fill() } } g.globalAlpha = 1 }
        if (grassAt.current) grassAt.current.style.transform = still ? '' : `skewX(${(Math.sin(t * 1.1) * .9 + Math.sin(t * 2.7) * .35).toFixed(2)}deg)`
      }
      frame = requestAnimationFrame(tick)
    })
    return () => { alive = false; cancelAnimationFrame(frame); clear() }
  }, [])

  const live = state === 'listening' || state === 'working' || inside, dark = inside && step >= 3
  const label = inside ? (dark ? 'Done' : `Step ${step + 1}`) : state === 'listening' ? `0:0${secs}` : `Step ${step + 1}`
  const ink = inside && !dark ? '#000' : '#fff', card = dark ? '#1c1c1e' : '#fff'
  const chosen = STATES.find(s => s[0] === state)
  return <div className="kb">
    <style>{`@font-face{font-family:KRS;src:url(${serif});font-weight:100 900}`}</style>
    <div className="kb-fit"><div className="kb-phone">
      <div style={{ visibility: inside ? 'hidden' : 'visible' }}>
        <img className="kb-layer" src={sky} alt="" />
        <canvas ref={dotsAt} aria-hidden="true" /><canvas ref={birdAt} role="img" aria-label={`The kestrel. ${chosen[2]}`} />
        <img ref={grassAt} className="kb-grass" src={grass} alt="" />
        {state === 'ready' && <p style={{ position: 'absolute', left: 24, top: 68, margin: 0, color: '#fff', font: '700 24px/30px Inter,-apple-system,sans-serif', letterSpacing: -1.2 }}>Kestrel</p>}
        {state === 'listening' && <p className="kb-serif" style={{ top: 112, fontSize: 40, lineHeight: '46px' }}>{words.slice(0, heard).join(' ')}</p>}
        {state === 'working' && !playing && <><p className="kb-serif" style={{ top: 560, fontSize: 32, lineHeight: '38px' }}>{STEPS[step]}</p></>}
        {state === 'done' && <p className="kb-serif" style={{ top: 112, fontSize: 40, lineHeight: '46px' }}>Dark mode is on</p>}
        <button className="kb-cta" onClick={() => state === 'ready' ? play() : show('ready')}>{state === 'ready' || state === 'done' ? 'Talk' : 'Stop'}</button>
      </div>
      {inside && <div className="kb-set" style={{ background: dark ? '#000' : '#f2f2f7', color: ink }}>
        <b style={{ position: 'absolute', top: 62, width: 393, textAlign: 'center', fontWeight: 600 }}>{step ? 'Display & Brightness' : 'Settings'}</b>
        {step ? <><div className="card" style={{ top: 118, height: 226, background: card }}>{[['Light', 59, '#c3dcef', !dark], ['Dark', 202, '#131e2b', dark]].map(([n, x, c, on]) => <div key={n} style={{ position: 'absolute', left: x, top: 20, width: 100, textAlign: 'center' }}><div style={{ margin: '0 auto 6px', width: 66, height: 132, borderRadius: 12, background: c, border: '1px solid #8884' }} />{n}<div style={{ margin: '3px auto', width: 22, height: 22, borderRadius: 11, background: on ? '#0a84ff' : 'none', border: on ? 0 : '1.5px solid #8e8e93', color: '#fff', font: '700 14px/22px system-ui' }}>{on ? '✓' : ''}</div></div>)}</div>
          <div className="card" style={{ top: 368, height: 104, padding: '14px 18px', background: card }}>Text Size<br /><span style={{ position: 'relative', top: 28 }}>Bold Text</span></div></>
          : <div className="card" style={{ top: 118, height: 312, padding: '0 18px', background: card, lineHeight: '52px' }}>{['Wi-Fi', 'Bluetooth', 'General', 'Accessibility', 'Display & Brightness', 'Wallpaper'].map(n => <div key={n}>{n}</div>)}</div>}
      </div>}
      <span className="kb-status" style={{ left: 30, color: ink }}>9:41</span>
      <svg style={{ position: 'absolute', left: 337, top: 24 }} width="28" height="13" aria-hidden="true"><rect x=".5" y=".5" width="23" height="12" rx="3.500" fill="none" stroke={ink} opacity=".5" /><rect x="2.500" y="2.500" width="17" height="8" rx="2" fill={ink} /></svg>
      <div className="kb-island" style={{ width: live ? 228 : 125 }}>{live && icons && <>{dark ? <svg style={{ position: 'absolute', left: 12, top: 5 }} width="27" height="27" fill="none"><path d="m5 14 6 6L22 8" stroke="#f7f4ea" strokeWidth="3" strokeLinecap="round" strokeLinejoin="round" /></svg> : <img src={state === 'listening' ? icons.listen : step % 2 ? icons.flick : icons.dive} alt="" />}<span>{label}</span></>}</div>
    </div></div>
    <div>
      <button className="kb-play" onClick={play}>{playing ? 'Start again' : 'Play the whole thing'}</button>
      <div className="kb-list">{STATES.map(([id, name, text]) => <button key={id} aria-pressed={state === id} onClick={() => show(id)}><b>{name}</b>{text}</button>)}</div>
    </div>
  </div>
}
