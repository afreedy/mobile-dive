//! Keep the PID binding local to this connection. No page content,
//! app catalog, labels, or field values are needed to detect app switches.
//! `flight_elements_read` is the one call that returns labels, for plans made on
//! this phone. It asks for the state of switches and never for what a field holds.
//! Lookups never hold the device while they wait, so a slow app in front can't
//! delay a tap. Inputs and lookups run side by side.
use super::{c_string, find_touchscreen, quoted, with_room, AdapterHandle, Link, RRDevice, Stop};
use ictl_ax::{archive::Param, session::request, tree::{attr, trait_bit}, Element, Session};
use idevice::{core_device::{IndigoHidClient, UniversalHidServiceClient}, ReadWrite, RsdService as _};
use std::{ffi::c_char, fmt::Write as _, sync::Mutex, time::{Duration, Instant}};

type Ax = Session<Box<dyn ReadWrite>>;
type Status<T> = Result<T, &'static str>;

/// What a lookup needs of the device, taken once.
struct Way {
    device: usize,
    handle: AdapterHandle,
    port: u16,
    stop: Stop,
}
#[derive(Default)]
struct State {
    way: Option<Way>,
    ax: Option<Ax>,
}
pub struct FlightContext(Mutex<State>);

fn way(link: &Link, device: usize) -> Status<Way> {
    let port = link.handshake.services.get(ictl_ax::SERVICE).ok_or("ax-unavailable")?.port;
    Ok(Way { device, handle: link.handle.clone(), port, stop: Stop(link.stop.0) })
}
/// The app in front, and the channel it was asked on.
async fn front(state:&mut State,budget:Duration)->Status<ictl_ax::ObjectRef> {
    let way=state.way.as_mut().ok_or("ax-unavailable")?;
    if way.stop.raised() {return Err("stopped")}
    // A channel that already failed answers at once. Open another in the same
    // lookup, and never keep one that didn't answer for the next.
    let mut kept=state.ax.take().filter(|ax|!ax.is_closed());
    let front=loop {
        let reused=kept.is_some();
        let ax=match kept.take() {
            Some(ax)=>ax,
            None=>{
                let stream:Box<dyn ReadWrite>=Box::new(way.handle.connect(way.port).await.map_err(|_|"ax-connect")?);
                Ax::connect(stream,budget).await.map_err(|_|"ax-handshake")?
            }
        };
        match ax.frontmost_app_within(budget).await {
            Ok(front)=>{state.ax=Some(ax);break front}
            Err(_) if reused && ax.is_closed()=>{}
            Err(_)=>return Err("foreground"),
        }
    };
    if front.pid<=0 {return Err("invalid-pid")}
    if way.stop.raised() {return Err("stopped")}
    Ok(front)
}
async fn read(state:&mut State,budget:Duration)->Status<String> {
    let pid=front(state,budget).await?.pid;
    Ok(format!(r#"{{"ok":true,"pid":{pid}}}"#))
}

/// XCUIElementType of a switch and of a toggle.
const SWITCHES:[i64;2]=[40,41];
const SELECTED:u64=1<<3;
fn is_switch(e:&Element)->bool {e.traits & trait_bit::SWITCH != 0 || SWITCHES.contains(&e.xc_type)}
/// Something with a name on the lit page. Keyboard keys and the status bar aren't.
fn shown(e:&Element,pid:i64,width:f64,height:f64)->bool {
    let Some((x,y,w,h))=e.frame else {return false};
    e.pid()==pid && !e.label.trim().is_empty() && w>1.0 && h>1.0
        && e.traits & (trait_bit::KEYBOARD_KEY|trait_bit::STATUS_BAR) == 0
        && x+w/2.0>0.0 && x+w/2.0<width && y+h/2.0>0.0 && y+h/2.0<height
        // A page or a group carries the name of what is in it.
        && w*h < width*height*0.6
}
async fn elements(state:&mut State,budget:Duration)->Status<String> {
    let start=Instant::now();
    let root=front(state,budget).await?;
    let ax=state.ax.as_ref().ok_or("ax-closed")?;
    let left=budget.checked_sub(start.elapsed()).ok_or("timeout")?;
    let (list,cut)=ax.walk_report(root,500,left,trait_bit::KEYBOARD_KEY).await.map_err(|_|"walk")?;
    // Part of a page could hide a second control of the same name.
    if cut.is_some() {return Err("cut")}
    let (_,_,width,height)=list.first().and_then(|e|e.frame).ok_or("no-frame")?;
    if !(width>1.0 && height>1.0) {return Err("no-frame")}
    let mut out=String::with_capacity(4096);
    let _=write!(out,r#"{{"ok":true,"pid":{},"items":["#,root.pid);
    let value_param=[("attributes",Param::Ints(vec![attr::VALUE as i64]))];
    let mut first=true;
    for e in list.iter().skip(1).filter(|e|shown(e,root.pid,width,height)).take(250) {
        let (x,y,w,h)=e.frame.unwrap_or_default();
        let mut on="";
        if is_switch(e) {
            let value=if !e.value.is_empty() {
                e.value.clone()
            } else if e.object.is_some() {
                let left=budget.checked_sub(start.elapsed()).ok_or("timeout")?;
                let answer=ax.request_within(request::ATTRIBUTES,e.object,&value_param,left).await.map_err(|_|"switch")?;
                let (state,_)=ictl_ax::tree::element(e.object,&answer.result,None,0);
                state.value
            } else {
                String::new()
            };
            match value.as_str() {"1"=>on=r#","on":true"#,"0"=>on=r#","on":false"#,_=>{}}
        }
        let picked=if e.traits & SELECTED != 0 {r#","picked":true"#} else {""};
        let label:String=e.label.chars().take(160).collect();
        if !first {out.push(',');}
        first=false;
        let _=write!(out,r#"{{"words":{},"x":{:.4},"y":{:.4},"w":{:.4},"h":{:.4}{on}{picked}}}"#,quoted(&label),x/width,y/height,w/width,h/height);
    }
    out.push_str("]}");
    Ok(out)
}
fn error(reason:&str)->*mut c_char {
    c_string(format!(r#"{{"ok":false,"reason":{}}}"#,quoted(reason)))
}
unsafe fn fetch(ctx:*mut FlightContext,dev:*mut RRDevice,timeout_ms:u32,whole:bool)->*mut c_char {
    let (Some(ctx),Some(device))=(unsafe{ctx.as_ref()},unsafe{dev.as_ref()}) else{return error("invalid")};
    let budget=Duration::from_millis(u64::from(timeout_ms.min(6000)));
    let start=Instant::now();
    let answer=with_room(|| {
        let mut state=ctx.0.try_lock().map_err(|_|"busy".to_owned())?;
        let key=std::ptr::from_ref(device) as usize;
        if state.way.as_ref().is_some_and(|way|way.device!=key) {return Err("connection-changed".into())}
        if state.way.is_none() {
            // Held only to copy the address. An input under way ends first.
            state.way=Some(way(&device.link.lock().unwrap_or_else(|e|e.into_inner()),key)?);
        }
        let rem=budget.checked_sub(start.elapsed()).ok_or("timeout")?;
        device.runtime.block_on(async {
            let look=async {if whole {elements(&mut state,rem).await} else {read(&mut state,rem).await}};
            tokio::time::timeout(rem,look).await.map_err(|_|"timeout")?.map_err(str::to_owned)
        })
    });
    match answer {Ok(s)=>c_string(s),Err(reason)=>error(&reason)}
}
#[no_mangle]
pub extern "C" fn flight_context_new()->*mut FlightContext {Box::into_raw(Box::new(FlightContext(Mutex::default())))}
/// # Safety
/// Single owner, called only once, before disposing of the paired device.
#[no_mangle]
pub unsafe extern "C" fn flight_context_free(ctx:*mut FlightContext){
    if !ctx.is_null(){drop(unsafe{Box::from_raw(ctx)});}
}
/// # Safety
/// Both handles are live and for the same connection. One read at a time.
/// Inputs may run on another thread meanwhile.
#[no_mangle]
pub unsafe extern "C" fn flight_context_read(ctx:*mut FlightContext,dev:*mut RRDevice,ms:u32)->*mut c_char{
    unsafe{fetch(ctx,dev,ms,false)}
}
/// Names, places and switch states on the page in front. Uses the same channel as
/// the lookups above, so it takes turns with them.
/// # Safety
/// As for `flight_context_read`.
#[no_mangle]
pub unsafe extern "C" fn flight_elements_read(ctx:*mut FlightContext,dev:*mut RRDevice,ms:u32)->*mut c_char{
    unsafe{fetch(ctx,dev,ms,true)}
}

/// Opens the touch and key channels before the first action needs them. Sends
/// no input. An action opens whatever is still missing itself.
/// # Safety
/// The device is live.
#[no_mangle]
pub unsafe extern "C" fn flight_warm(dev:*mut RRDevice)->bool {
    let Some(device)=(unsafe{dev.as_ref()}) else {return false};
    with_room(|| {
        let mut link=device.link.lock().unwrap_or_else(|e|e.into_inner());
        if link.stop.raised() {return Err("stopped".into())}
        let link=&mut *link;
        device.runtime.block_on(async {
            tokio::time::timeout(Duration::from_millis(1500),async {
                let need_keys=link.keys.is_none();
                let (mut key_handle,mut key_hs)=(link.handle.clone(),link.handshake.clone());
                let hid_flow=async {
                    if link.hid.is_none() {link.hid=UniversalHidServiceClient::connect_rsd(&mut link.handle,&mut link.handshake).await.ok();}
                    if link.hid.is_some() && link.touchscreen.is_none() {link.touchscreen=find_touchscreen(link).await;}
                };
                let keys_flow=async {
                    if need_keys {IndigoHidClient::connect_rsd(&mut key_handle,&mut key_hs).await.ok()} else {None}
                };
                let ((),new_keys)=tokio::join!(hid_flow,keys_flow);
                if link.keys.is_none() {link.keys=new_keys;}
                link.hid.is_some() && link.touchscreen.is_some() && link.keys.is_some()
            }).await.map_err(|_|"timeout".to_owned())
        })
    }).unwrap_or(false)
}
