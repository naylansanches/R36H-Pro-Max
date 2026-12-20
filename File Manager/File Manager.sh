#!/bin/bash
export SDL_VIDEODRIVER=KMSDRM

printf '\n===== FILE MANAGER session %s =====\n' "$(date -Iseconds)" > /tmp/file_manager.log
sudo -n env SDL_VIDEODRIVER=KMSDRM XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" python3 -u - <<'PY' >> /tmp/file_manager.log 2>&1
import ctypes as c, time, glob, os, errno, shutil, stat, tempfile, threading, re
from pathlib import Path
import pwd, subprocess, json, math, bisect, random
from collections import OrderedDict
from functools import lru_cache
# Run with root privileges; retain the invoking user home for compatibility.
if os.geteuid()!=0 or 'SUDO_UID' not in os.environ:
 raise RuntimeError('Launch as ark with passwordless sudo')
uid=int(os.environ['SUDO_UID']); gid=int(os.environ['SUDO_GID'])
if uid==0: raise RuntimeError('Launch from a non-root user')
account=pwd.getpwuid(uid)
os.environ['HOME']=account.pw_dir

s=c.CDLL('libSDL2-2.0.so.0'); t=c.CDLL('libSDL2_ttf-2.0.so.0'); g=c.CDLL('libSDL2_gfx-1.0.so.0')
P=c.c_void_p; I=c.c_int; U=c.c_uint8
class Rect(c.Structure): _fields_=[('x',I),('y',I),('w',I),('h',I)]
class Color(c.Structure): _fields_=[('r',U),('g',U),('b',U),('a',U)]
@lru_cache(maxsize=256)
def bind(lib,n,r,*a):
 f=getattr(lib,n); f.restype=r; f.argtypes=a; return f
init=bind(s,'SDL_Init',I,c.c_uint32); err=bind(s,'SDL_GetError',c.c_char_p)
window=bind(s,'SDL_CreateWindow',P,c.c_char_p,I,I,I,I,c.c_uint32)
renderer=bind(s,'SDL_CreateRenderer',P,P,I,c.c_uint32)
color=bind(s,'SDL_SetRenderDrawColor',I,P,U,U,U,U); clear=bind(s,'SDL_RenderClear',I,P); present=bind(s,'SDL_RenderPresent',None,P)
logical=bind(s,'SDL_RenderSetLogicalSize',I,P,I,I)
roundbox=bind(g,'roundedBoxRGBA',I,P,*([c.c_int16]*5),U,U,U,U)
openfont=bind(t,'TTF_OpenFont',P,c.c_char_p,I); rendertext=bind(t,'TTF_RenderUTF8_Blended',P,P,c.c_char_p,Color)
texture=bind(s,'SDL_CreateTextureFromSurface',P,P,P); query=bind(s,'SDL_QueryTexture',I,P,P,P,c.POINTER(I),c.POINTER(I)); copy=bind(s,'SDL_RenderCopy',I,P,P,P,c.POINTER(Rect)); free=bind(s,'SDL_FreeSurface',None,P); destroy=bind(s,'SDL_DestroyTexture',None,P)
poll=bind(s,'SDL_PollEvent',I,P); joystick=bind(s,'SDL_JoystickOpen',P,I)
if init(0x20|0x200|0x4000): raise RuntimeError(err())
w=r=None; fonts={}; joys=[]
try:
 w=window(b'File Manager',0,0,1024,768,0x1001)
 if not w: raise RuntimeError(err())
 r=renderer(w,-1,6) or renderer(w,-1,2) or renderer(w,-1,0)
 if not r: raise RuntimeError(err())
 logical(r,1024,768)
 if t.TTF_Init(): raise RuntimeError(err())
 def system_font(pattern):
  try:
   path=subprocess.check_output(['fc-match','-f','%{file}',pattern],stderr=subprocess.DEVNULL,timeout=5).decode().strip()
   return path if os.path.isfile(path) else None
  except (OSError,subprocess.SubprocessError,UnicodeError):return None
 def font_candidates(pattern,fallback):
  matched=system_font(pattern)
  return list(dict.fromkeys(([matched] if matched else [])+sorted(glob.glob('/usr/share/fonts/**/'+fallback,recursive=True))))
 regular_paths=font_candidates('sans-serif:style=Regular','DejaVuSans.ttf')
 bold_paths=font_candidates('sans-serif:style=Bold','DejaVuSans-Bold.ttf')
 mono_paths=font_candidates('monospace:style=Regular','DejaVuSansMono.ttf')
 regular_paths+=sorted(glob.glob('/usr/share/fonts/**/*.ttf',recursive=True))
 def open_candidates(candidates,size):
  for path in candidates:
   f=openfont(os.fsencode(path),size)
   if f:return f
  return None
 t.TTF_SetFontStyle.argtypes=[P,I]
 def bold_font(size):
  for path in bold_paths:
   f=openfont(os.fsencode(path),size)
   if f: return f
  f=open_candidates(regular_paths,size)
  if f: t.TTF_SetFontStyle(f,1)
  return f
 font_sizes={21:20,22:20,24:25,26:25,27:25,28:30,32:30,36:30}
 face_cache={}
 def get_face(size,bold=False):
  key=(size,bold)
  if key not in face_cache:
   f=bold_font(size) if bold else open_candidates(regular_paths,size)
   if not f: raise RuntimeError(err())
   face_cache[key]=f
  return face_cache[key]
 for size in (15,16,18,20,21,22,24,25,26,27,28,29,30,32,36,50):
  fonts[size]=get_face(font_sizes.get(size,size),size in (22,28))
 for size in (22,26,28): fonts[(size,"regular")]=get_face(font_sizes.get(size,size))
 fonts[(26,"bold")]=get_face(25,True)
 fonts[('view',25)]=get_face(25)
 fonts[('mono',25)]=open_candidates(mono_paths,25)
 if not fonts[('mono',25)]:
  del fonts[('mono',25)]
  raise RuntimeError('No usable monospace font found')
 fonts[('header',30)]=get_face(30)
 fonts[('header',25)]=fonts[('view',25)]
 fonts[19]=get_face(18,True)
 for i in range(s.SDL_NumJoysticks()):
  j=joystick(i)
  if j: joys.append(j)
 white=(255,255,255); yellow=(250,204,21); red=(248,113,113); green=(74,222,128); card=(19,19,19); track=(77,77,77); secondary=(38,38,38); selection=(191,191,191); disabled_bg=(13,13,13)
 def box(x,y,width,height,radius,col,alpha=255):
  if width<=0 or height<=0: return
  if radius>0 and width<2*radius+1 and height>=width:
   rr=min(radius,width/2,height/2)
   blend(r,1 if alpha<255 else 0); color(r,*col,alpha)
   for yy in range(height):
    d=max(0,rr-(yy+.5),yy+.5-(height-rr))
    inset=max(0,int(rr-math.sqrt(max(0,rr*rr-d*d))))
    if width>2*inset: fill(r,c.byref(Rect(x+inset,y+yy,width-2*inset,1)))
  elif width<3:
   blend(r,1 if alpha<255 else 0); color(r,*col,alpha); bind(s,'SDL_RenderFillRect',I,P,c.POINTER(Rect))(r,c.byref(Rect(x,y,width,height)))
  else: roundbox(r,x,y,x+width-1,y+height-1,min(radius,(width-1)//2,(height-1)//2),*col,alpha)
  blend(r,0)
 @lru_cache(maxsize=1)
 def static_progress_geometry():
  # Embedded versioned geometry: no SD writes or supersampling on cache hits.
  import base64,zlib
  raw=json.loads(zlib.decompress(base64.b64decode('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')))
  return {k:{int(c):rows for c,rows in v.items()} for k,v in raw.items()}
 @lru_cache(maxsize=256)
 def progress_geometry(width,height):
  if height==20:
   saved=static_progress_geometry().get(str(float(width)))
   if saved is not None: return saved
  # Independent elliptical corner radii keep a rounded cap even below 12 px.
  rx=ry=min(5.,width/2.,height/2.)
  groups={}; pixels=math.ceil(width); edge=min(pixels,math.ceil(rx)+1)
  for yy in range(height):
   if pixels>2*edge: groups.setdefault(64,[]).append((edge,yy,pixels-2*edge,1))
   for xx in sorted(set(range(edge))|set(range(pixels-edge,pixels))):
    hits=0
    for sy in range(8):
     for sx in range(8):
      px=xx+(sx+.5)/8; py=yy+(sy+.5)/8
      if px>=width: continue
      dx=max(0.,rx-px,px-(width-rx)); dy=max(0.,ry-py,py-(height-ry))
      hits+=(dx/rx)**2+(dy/ry)**2<=1.
    if hits: groups.setdefault(hits,[]).append((xx,yy,1,1))
  return groups
 def progress_shape(x,y,width,height,col,alpha=255):
  if width<=0 or height<=0: return
  width=max(.125,round(width*8)/8)
  for coverage,coords in progress_geometry(width,height).items():
   aa=(alpha*coverage+32)//64
   if not aa: continue
   blend(r,1 if aa<255 else 0); color(r,*col,aa)
   rows=[Rect(x+xx,y+yy,ww,hh) for xx,yy,ww,hh in coords]
   bind(s,'SDL_RenderFillRects',I,P,c.POINTER(Rect),I)(r,(Rect*len(rows))(*rows),len(rows))
  blend(r,0)
 def audio_progress_shape(x,y,width,height,col,alpha=255):
  if width<=0: return
  width=max(.125,round(width*8)/8)
  if width<14:
   progress_shape(x,y,width,height,col,alpha); return
  whole=int(width); reference=14+(width-whole); extra=whole-14
  for coverage,coords in progress_geometry(reference,height).items():
   aa=(alpha*coverage+32)//64
   if not aa: continue
   blend(r,1 if aa<255 else 0); color(r,*col,aa)
   rows=[]
   for xx,yy,ww,hh in coords:
    if xx==6 and ww==math.ceil(reference)-12: ww+=extra
    elif xx>=math.ceil(reference)-6: xx+=extra
    rows.append(Rect(x+xx,y+yy,ww,hh))
   bind(s,'SDL_RenderFillRects',I,P,c.POINTER(Rect),I)(r,(Rect*len(rows))(*rows),len(rows))
  blend(r,0)
 def tint(col,bg,alpha=191):
  return tuple((a*alpha+b*(255-alpha)+127)//255 for a,b in zip(col,bg))
 text_cache=OrderedDict(); text_bytes=0
 alpha_mod=bind(s,'SDL_SetTextureAlphaMod',I,P,U)
 def clear_text_cache():
  global text_bytes
  for tx,_,_ in text_cache.values(): destroy(tx)
  text_cache.clear(); text_bytes=0
 def text(msg,x,y,size=18,col=white,align='left',opacity=1):
  global text_bytes
  key=(str(msg),size,col); item=text_cache.get(key)
  if item is None:
   sf=rendertext(fonts[size],key[0].encode('utf-8','replace'),Color(*col,255))
   if not sf: return
   tx=texture(r,sf); free(sf)
   if not tx: return
   a=I(); b=I(); query(tx,None,None,c.byref(a),c.byref(b)); item=(tx,a.value,b.value)
   text_cache[key]=item; text_bytes+=a.value*b.value*4
   while len(text_cache)>1 and (len(text_cache)>384 or text_bytes>8*1024*1024):
    _,(old,ow,oh)=text_cache.popitem(last=False); destroy(old); text_bytes-=ow*oh*4
  else: text_cache.move_to_end(key)
  tx,ww,hh=item
  dst=Rect(x-(ww//2 if align=='center' else ww if align=='right' else 0),y-hh//2,ww,hh)
  alpha_mod(tx,round(191*opacity)); copy(r,tx,None,c.byref(dst))

 paths=['/','/roms']; entries=[[],[]]; readable=[False,False]; selected=[0,0]; offsets=[0,0]; active=0; notice=''; notice_until=0; dirty=True
 def set_notice(message):
  global notice,notice_until,dirty
  notice=message.rstrip('.') if message else ''; notice_until=time.monotonic()+3 if message else 0; dirty=True
 HEADER_PAD=20
 HEADER_FONT=('header',25)
 HEADER_SIDE=20
 HEADER_LINE=CONTENT_TOP=None
 VISIBLE_ROWS=10
 marked={}
 menu=''; choice=0; pending=None


 def menu_labels():
  if search is not None and search.get('ready') and search.get('menu'):
   p=search['results'][search['index']][0] if search['results'] else ''
   return (['Extract'] if is_archive(p) else ['Open'])+['Open location','Rename','Move','Copy','Delete']+([] if is_archive(p) else ['Compress'])
  items=targets(); archives=bool(items) and all(is_archive(p) for p in items)
  single=len(items)==1
  primary=['Extract'] if single and archives else ['Open'] if single else []
  return (['Paste'] if pending else [])+primary+(['Rename'] if single else [])+['Move','Copy','Delete']+(['Extract'] if archives and not single else ['Compress'] if items and not archives else [])+['Search','Select all']+(['Select none'] if any(os.path.join(paths[active],e[0]) in marked for e in entries[active]) else [])+['New folder','Exit']
 def amount(n): return f'{n/1024**3:.1f} GB' if n>=1024**3 else f'{n/1024**2:.1f} MB' if n>=1024**2 else f'{n/1024:.1f} KB' if n>=1024 else f'{n} B'
 def operation_error(e):
  messages={errno.EPERM:'Permission denied',errno.EACCES:'Permission denied',errno.ENOSPC:'Not enough space',errno.ENOENT:'Item not found',errno.EROFS:'Read-only file system',errno.EINVAL:'Invalid argument',errno.EEXIST:'Item already exists',errno.ENOTEMPTY:'Folder is not empty',errno.EBUSY:'Resource is busy',errno.ENAMETOOLONG:'File name is too long'}
  reason=messages.get(getattr(e,'errno',None)) or getattr(e,'strerror',None) or str(e) or type(e).__name__
  return reason
 SIZE_PENDING=object()
 def scan_directory(target):
  # Resolve the directory once, including symlinked paths such as /bin.
  # DirEntry.is_dir() still follows symlinks, so linked folders sort normally.
  folders=[]; files=[]; fd=None
  try:
   source=target
   if os.scandir in os.supports_fd and hasattr(os,'O_DIRECTORY'):
    fd=os.open(target,os.O_RDONLY|os.O_DIRECTORY)
    source=fd
   with os.scandir(source) as it:
    for e in it:
     try: d=e.is_dir()
     except OSError: d=False
     if d: folders.append((e.name,True,0))
     else: files.append((e.name,False,SIZE_PENDING))
  finally:
   if fd is not None: os.close(fd)
  # Sort each group in place, keeping the same stable case-insensitive order.
  key=lambda e:e[0].casefold()
  folders.sort(key=key); files.sort(key=key); folders.extend(files)
  return folders
 def refresh(i,p=None):
  global notice
  if search is not None: search.pop('display_sizes',None)
  target=paths[i] if p is None else os.path.abspath(p)
  try:
   entries[i]=scan_directory(target)
   readable[i]=True; paths[i]=target; selected[i]=offsets[i]=0; set_notice('')
   return True
  except OSError as e:
   if p is None: readable[i]=False; entries[i]=[]; selected[i]=offsets[i]=0
   set_notice(operation_error(e))
   print(repr(e),flush=True)
   return False
 def navigate(p):
  global notice
  if refresh(active,p): marked.clear()
  else:
   message=notice; set_notice(''); ask(message,lambda:None)
 keyboard=None
 KEY_HEIGHT=62; KEY_GAP=8; KEYBOARD_HEIGHT=5*KEY_HEIGHT+4*KEY_GAP+40; KEYBOARD_TOP=748-KEYBOARD_HEIGHT
 accents={'a':'áãàâäåæª','e':'èéêęëėē','i':'ìíîīïį','o':'öòôõóºōøœ','u':'ūùúüû'}
 def accent_key():
  if keyboard is None or dialog is not None or keyboard.get('accent') or keyboard['page']!=0 or keyboard['row']<0: return None
  key=key_rects(0,keyboard['row'],keyboard['title']=='EDITOR')[keyboard['col']][0]
  return key if key in accents else None
 def open_accent(b,key):
  global dirty
  b['accent']=[key,0]; dirty=True
 layouts=[
 [list('1234567890'),list('qwertyuiop'),list('asdfghjklç'),['Shift']+list('zxcvbnm')+['Backspace'],['?123',',','Space','.','OK']],
 [list('1234567890'),list('@#$_&-+()/'),['*','"',"'",':',';','!','?','=','<','>'],['=\\<','[',']','{','}','%','\\','|','Backspace'],['ABC','1234','Space','.','OK']],
 [['+','1','2','3','%'],['-','4','5','6','/'],['*','7','8','9','Backspace'],['=',',','0',':','_'],['ABC','!?#','Space','.','OK']],
 [list('1234567890'),list('~`|•√π÷×§Δ'),list('£¢€¥^°={}\\'),['?123','Tab','©','®','™','✓','[',']','Backspace'],['ABC','<','Space','>','OK']]]
 def open_keyboard(title,value,callback,cancel=None):
  global keyboard,dirty
  dirty=True
  keyboard=dict(title=title,value=value,cursor=0 if title=='EDITOR' else len(value),callback=callback,page=0,row=-1,col=0,alert='',cancel=cancel,shift=0)
 @lru_cache(maxsize=64)
 def key_rects(page,row,editor=True):
  keys=list(layouts[page][row]); weights=[1]*len(keys)
  if row==4:
   weights=[1.5,1,5,1,1.5]
   if editor: keys[-1]='Enter'
  elif row==3 and page!=2: weights=[1.5]+[1]*7+[1.5]
  total=sum(weights); result=[]; cumulative=0
  for key,weight in zip(keys,weights):
   left=40+round(952*cumulative/total); cumulative+=weight
   right=40+round(952*cumulative/total)-8
   result.append((key,left,right-left))
  return result
 def replace_selection(b):
  end=b.pop('rename_selection',None)
  if end is not None: b['value']=b['value'][end:]; b['cursor']=0
 def leave_selection(b):
  end=b.pop('rename_selection',None)
  if end is not None: b['cursor']=end
 def keyboard_action(k):
  global keyboard
  b=keyboard; editor=b['title']=='EDITOR'
  if b.get('accent'):
   key,i=b['accent']; chars=accents[key]; n=len(chars)
   if k in ('back','exit'): b.pop('accent'); return
   if k in ('left','right','up','down'):
    b['accent'][1]=max(0,min(n-1,i+{'left':-1,'right':1,'up':-5,'down':5}[k])); return
   if k=='open':
    ch=chars[i].upper() if b['shift'] else chars[i]; replace_selection(b); pos=b['cursor']; v=b['value']; b['value']=v[:pos]+ch+v[pos:]; b['cursor']=pos+len(ch)
    if b['shift']==1: b['shift']=0
    b.pop('accent')
   return
  if k in ('back','exit') or (editor and k=='up' and b['row']==0):
   if editor:
    message=b['callback'](b['value'])
    if message: ask(message,lambda:None); return
    viewer['pos']=b['cursor']
   keyboard=None
   if not editor and b['cancel']: b['cancel']()
   return
  v=b['value']; pos=b['cursor']; page=b['page']; row=b['row']; col=b['col']
  if editor and 0<pos<len(v) and v[pos-1:pos+1]=='\r\n': pos-=1; b['cursor']=pos
  if editor and k in ('colback','colforward'):
   b['cursor']=max(0,min(len(v),pos+(-10 if k=='colback' else 10)))
   if 0<b['cursor']<len(v) and v[b['cursor']-1:b['cursor']+1]=='\r\n': b['cursor']+=-1 if k=='colback' else 1
   return
  if row==-1:
   if k=='down': b['row']=0; b['col']=0
   elif k in ('left','right'): b['cursor']=max(0,min(len(v),pos+(-1 if k=='left' else 1)))
   return
  if k in ('pageup','pagedown'): leave_selection(b); pos=b['cursor']; b['cursor']=max(0,min(len(v),pos+(-1 if k=='pageup' else 1))); return
  if k in ('left','right'): b['col']=(col+(-1 if k=='left' else 1))%len(key_rects(page,row,editor)); return
  if k in ('up','down'):
   old=key_rects(page,row,editor)[col]; center=old[1]+old[2]/2; row+=-1 if k=='up' else 1
   if row<0: b['row']=-1; leave_selection(b); return
   row=min(4,row); b['row']=row; b['col']=min(range(len(key_rects(page,row,editor))),key=lambda j:abs(key_rects(page,row,editor)[j][1]+key_rects(page,row,editor)[j][2]/2-center)); return
  key='Backspace' if k=='mark' else 'Space' if k=='menu' else key_rects(page,row,editor)[col][0] if k=='open' else None
  if key is None: return
  if key=='Shift': b['shift']=(b['shift']+1)%3; return
  if key in ('ABC','?123','!?#','1234','=\\<'):
   b['page']={'ABC':0,'?123':1,'!?#':1,'1234':2,'=\\<':3}[key]; b['row']=b['col']=0; return
  if key=='OK' or (key=='Enter' and not editor):
   if b['title'] not in ('ENTER PASSWORD','EDITOR','SEARCH') and (not v.strip() or v in ('.','..') or '/' in v or '\x00' in v):
    ask('Invalid name',lambda:None); return
   if b['title']=='SEARCH' and not v.strip(): ask('Invalid search',lambda:None); return
   keyboard=None
   if editor: viewer['pos']=b['cursor']
   try: message=b['callback'](v)
   except OSError as e: message=operation_error(e)
   if message: keyboard=b; ask(message,lambda:None)
   return
  if key=='Backspace':
   if 'rename_selection' in b: replace_selection(b); return
   if pos:
    n=2 if editor and v[max(0,pos-2):pos]=='\r\n' else 1; b['value']=v[:pos-n]+v[pos:]; b['cursor']=pos-n
   return
  ch=('\t' if editor else '%') if key=='Tab' else ' ' if key=='Space' else viewer['newline'] if key=='Enter' else key.upper() if page==0 and b['shift'] else key
  if editor and len(v)+len(ch)>EDITOR_LIMIT: ask(EDITOR_LIMIT_MESSAGE,lambda:None); return
  replace_selection(b); v=b['value']; pos=b['cursor']
  b['value']=v[:pos]+ch+v[pos:]; b['cursor']=pos+len(ch)
  if b['shift']==1 and ch.isalpha(): b['shift']=0
 def rename_safe(src,dst):
  # Prefer atomic no-replace; older exFAT drivers reject the flag.
  libc=c.CDLL(None,use_errno=True)
  fn=getattr(libc,'renameat2',None)
  if fn is not None:
   fn.argtypes=[I,c.c_char_p,I,c.c_char_p,c.c_uint]; fn.restype=I
   if not fn(-100,os.fsencode(src),-100,os.fsencode(dst),1): return
   code=c.get_errno()
   if code not in (errno.EINVAL,errno.ENOSYS,errno.EOPNOTSUPP): raise OSError(code,os.strerror(code))
  # Compatibility fallback: check immediately before ordinary rename.
  # Not atomic against concurrent writers on unsupported filesystems.
  if os.path.lexists(dst): raise FileExistsError(errno.EEXIST,os.strerror(errno.EEXIST),dst)
  os.rename(src,dst)
 def root_folder(path):
  return os.path.realpath(path)=='/'
 def protected_item(path):
  return root_folder(os.path.dirname(os.path.abspath(path)))
 def root_warning():
  ask('PROTECTED ROOT FOLDER',lambda:None)
 def queue_transfer(mode,items):
  global pending
  if mode=='Move' and any(protected_item(p) for p in items): root_warning(); return
  pending=(mode,items); set_notice('')
 def begin_name(rename=False):
  global notice
  i=active; parent=os.path.dirname(targets()[0]) if rename and search is not None and search.get('menu') and targets() else paths[i]
  if rename and not targets(): set_notice('No items selected'); return
  if root_folder(parent): root_warning(); return
  old=os.path.basename(targets()[0]) if rename else ''
  src=os.path.join(parent,old)
  def commit(name):
   global notice
   dst=os.path.join(parent,name)
   if rename and name==old: return None
   if os.path.lexists(dst): return operation_error(OSError(errno.EEXIST,os.strerror(errno.EEXIST)))
   try:
    if rename: rename_safe(src,dst)
    else: os.mkdir(dst)
   except FileExistsError as e: return operation_error(e)
   marked.pop(src,None)
   if search is not None and search.get('ready'):
    for idx,(path,isdir) in enumerate(search['results']):
     if path==src: search['results'][idx]=(dst,isdir)
   for j in range(2):
    if paths[j]==parent:
     refresh(j)
     for n,e in enumerate(entries[j]):
      if e[0]==name: selected[j]=n; offsets[j]=max(0,n-VISIBLE_ROWS+1); break
   set_notice('Operation completed')
   return None
  open_keyboard('RENAME' if rename else 'NEW FOLDER',old,commit)
  if rename:
   end=len(old) if os.path.isdir(src) else len(os.path.splitext(old)[0])
   keyboard.update(cursor=end,rename_selection=end,row=3,col=0)
 dialog=None
 def ask(message, callback, cancel=None, default=0, destination=None):
  global dialog
  if cancel is None: print('Operation failed:',message,flush=True)
  dialog=dict(message=message,callback=callback,cancel=cancel,choice=default,destination=destination)
 def targets():
  if search is not None and search.get('ready') and search.get('menu'):
   return [search['results'][search['index']][0]] if search['results'] else []
  parent=paths[active]
  chosen=[p for p in marked if os.path.dirname(p)==parent]
  return chosen or ([os.path.join(parent,entries[active][selected[active]][0])] if entries[active] else [])
 def kind(p):
  m=os.lstat(p).st_mode
  if stat.S_ISLNK(m): return 'link'
  if stat.S_ISDIR(m): return 'dir'
  if stat.S_ISREG(m): return 'file'
  raise OSError('Unsupported item: '+p)
 def inside(p,q):
  return os.path.commonpath([os.path.realpath(p),os.path.realpath(q)])==os.path.realpath(q)
 def plan(src,dst,j):
  checkpoint(j); k=kind(src)
  if os.path.lexists(dst):
   d=kind(dst)
   if k!=d: raise OSError('Different item types: '+dst)
   if k!='dir':
    if os.path.samestat(os.lstat(src),os.lstat(dst)): raise OSError('Source and destination are the same')
    return 1
  if k=='dir':
   found=0
   for n in os.listdir(src):
    found+=plan(os.path.join(src,n),os.path.join(dst,n),j)
   return found
  return 0
 job=None
 class Cancelled(Exception): pass
 def checkpoint(j):
  while not j['gate'].wait(.1):
   if j['stop'].is_set(): raise Cancelled()
  if j['stop'].is_set(): raise Cancelled()
 def scan(p,j):
  checkpoint(j); k=kind(p)
  if k=='dir':
   count=1; total=0
   for n in os.listdir(p):
    c,b=scan(os.path.join(p,n),j); count+=c; total+=b
   return count,total
  return 1,os.lstat(p).st_size if k=='file' else 0
 def preserve(src,dst):
  st=os.lstat(src)
  try: os.chown(dst,st.st_uid,st.st_gid,follow_symlinks=False)
  except OSError as e:
   if e.errno not in (errno.EPERM,errno.EOPNOTSUPP,errno.ENOSYS,errno.EINVAL): raise
  shutil.copystat(src,dst,follow_symlinks=False)
 def conflict_decision(src,dst,j,name=None):
  if j['policy']: return j['policy']
  j['answer'].clear(); j['decision']=None
  j['conflict']=(name or os.path.basename(src),os.lstat(src).st_size,os.lstat(dst).st_size)
  j['conflict_options']=('skip','replace','skip_all','replace_all','cancel') if j['remaining_conflicts']>1 else ('skip','replace','cancel')
  j['remaining_conflicts']=max(0,j['remaining_conflicts']-1)
  j['conflict_choice']=j['conflict_options'].index('replace'); j['phase']='confirm'
  while not j['answer'].wait(.1): checkpoint(j)
  checkpoint(j)
  decision=j['decision']; j['phase']='run'
  if decision=='cancel': raise Cancelled()
  if decision.endswith('_all'):
   decision=decision[:-4]; j['policy']=decision
  return decision
 def transfer(src,dst,j):
  checkpoint(j); k=kind(src); j['name']=os.path.basename(src)
  if k=='dir':
   created=not os.path.lexists(dst)
   if created: os.mkdir(dst)
   elif kind(dst)!='dir': raise OSError('Destination type changed')
   complete=True
   for n in os.listdir(src):
    if not transfer(os.path.join(src,n),os.path.join(dst,n),j): complete=False
   if created: preserve(src,dst)
   j['count']+=1
   return complete
  replace=False
  if os.path.lexists(dst):
   if kind(dst)!=k or os.path.samestat(os.lstat(src),os.lstat(dst)): raise OSError('Destination type changed or same item')
   if conflict_decision(src,dst,j)=='skip':
    j['skipped']+=1; j['count']+=1; j['skipped_bytes']+=os.lstat(src).st_size if k=='file' else 0
    return False
   replace=True
  with tempfile.TemporaryDirectory(prefix='.fm-',dir=os.path.dirname(dst)) as tmp:
   stage=os.path.join(tmp,'item')
   if k=='link': os.symlink(os.readlink(src),stage)
   else:
    with open(src,'rb') as f, open(stage,'wb') as out:
     while True:
      checkpoint(j); data=f.read(1024*1024)
      if not data: break
      out.write(data); j['bytes']+=len(data)
    preserve(src,stage)
   if k=='link': preserve(src,stage)
   checkpoint(j)
   if os.path.lexists(dst):
    if not replace or kind(dst)!=k or os.path.samestat(os.lstat(src),os.lstat(dst)): raise OSError('Destination changed')
    os.replace(stage,dst)
   else: rename_safe(stage,dst)
  j['count']+=1
  return True
 def refresh_all():
  for i in range(2): refresh(i)
 def remove_item(p):
  if kind(p)=='dir': shutil.rmtree(p)
  else: os.unlink(p)
 def delete_tree(p,j):
  checkpoint(j); j['name']=os.path.basename(p)
  if kind(p)=='dir':
   for n in os.listdir(p): delete_tree(os.path.join(p,n),j)
   checkpoint(j); os.rmdir(p)
  else: os.unlink(p)
  j['count']+=1
 def archive_suffix(p):
  return next((x for x in ('.tar.gz','.tar.bz2','.tar.xz','.tar.zst','.tgz','.tbz2','.txz','.tzst','.zip','.7z','.tar','.rar','.iso','.cab') if p.lower().endswith(x)),None)
 def is_archive(p): return bool(archive_suffix(p)) and os.path.isfile(p) and not os.path.islink(p)
 def compress_selected():
  items=targets(); parent=os.path.dirname(items[0]) if search is not None and search.get('menu') and items else paths[active]
  if not items or all(is_archive(p) for p in items): return
  if root_folder(parent): root_warning(); return
  name=os.path.basename(items[0]); name=os.path.splitext(name)[0] if kind(items[0])=='file' else name
  dst=os.path.join(parent,name+'.zip'); suffix=1
  while os.path.lexists(dst):
   dst=os.path.join(parent,f'{name} ({suffix}).zip'); suffix+=1
  msg='COMPRESS ITEM?' if len(items)==1 else 'COMPRESS ITEMS?'
  ask(msg,lambda:start_job('Compress',items,('ZIP',dst)),lambda:None,default=1,destination=dst)
 def extract_selected(items):
  if not items or not all(is_archive(p) for p in items): return
  name=os.path.basename(items[0])[:-len(archive_suffix(items[0]))]
  if name in ('','.','..'): ask('Invalid archive name',lambda:None); return
  parent=os.path.dirname(items[0])
  if root_folder(parent): root_warning(); return
  dst=os.path.join(parent,name); i=1
  while os.path.lexists(dst) and (os.path.islink(dst) or not os.path.isdir(dst)):
   dst=os.path.join(parent,f'{name} ({i})'); i+=1
  name=os.path.basename(dst)
  msg='EXTRACT ITEM?' if len(items)==1 else 'EXTRACT ITEMS?'
  ask(msg,lambda:start_job('Extract',items,dst),lambda:None,default=1,destination=dst)
 def space_check(path,n):
  v=os.statvfs(path)
  if n>v.f_bavail*(v.f_frsize or v.f_bsize): raise OSError(errno.ENOSPC,os.strerror(errno.ENOSPC))
 def archive_entries(items,j):
  for p in items:
   checkpoint(j); k=kind(p)
   if k=='link': raise OSError('Symbolic links are not supported in archives')
   yield p,k
   if k=='dir': yield from archive_entries([os.path.join(p,n) for n in sorted(os.listdir(p))],j)
 def archive_worker(mode,items,dest,j):
  import zipfile
  if mode=='Compress':
   _,dst=dest; parent=os.path.dirname(dst); records=list(archive_entries(items,j)); j['total']=len(records); j['size']=sum(os.path.getsize(p) for p,k in records if k=='file'); space_check(parent,j['size']+max(1048576,j['size']//100)); j['phase']='run'
   with tempfile.TemporaryDirectory(prefix='.fm-',dir=parent) as tmp:
    stage=os.path.join(tmp,'archive'); base=os.path.dirname(items[0])
    class Reader:
     def __init__(self,f): self.f=f
     def read(self,n=-1):
      checkpoint(j); b=self.f.read(n); j['bytes']+=len(b); return b
    with zipfile.ZipFile(stage,'w',compression=zipfile.ZIP_DEFLATED,compresslevel=3,allowZip64=True) as z:
     for p,k in records:
      checkpoint(j); j['name']=os.path.basename(p); name=os.path.relpath(p,base)
      if k=='dir': z.write(p,name)
      else:
       with open(p,'rb') as f,z.open(name,'w',force_zip64=True) as out:
        shutil.copyfileobj(Reader(f),out,1024*1024)
      j['count']+=1
    checkpoint(j)
    if os.path.lexists(dst):
     if kind(dst)!='file': raise OSError('Different item types')
     j['remaining_conflicts']=1
     if conflict_decision(stage,dst,j,os.path.basename(dst))=='skip': return
     checkpoint(j); os.replace(stage,dst)
    else: rename_safe(stage,dst)
   return
  # libarchive streams data without trusting archive paths or metadata.
  lib=c.CDLL('libarchive.so.13'); new=bind(lib,'archive_read_new',P); support=bind(lib,'archive_read_support_filter_all',I,P); formats_all=bind(lib,'archive_read_support_format_all',I,P); op=bind(lib,'archive_read_open_filename',I,P,c.c_char_p,c.c_size_t); nxt=bind(lib,'archive_read_next_header',I,P,c.POINTER(P)); pathname=bind(lib,'archive_entry_pathname',c.c_char_p,P); ftype=bind(lib,'archive_entry_filetype',I,P); esize=bind(lib,'archive_entry_size',c.c_int64,P); hard=bind(lib,'archive_entry_hardlink',c.c_char_p,P); sym=bind(lib,'archive_entry_symlink',c.c_char_p,P); read=bind(lib,'archive_read_data',c.c_ssize_t,P,P,c.c_size_t); close=bind(lib,'archive_read_free',I,P); error=bind(lib,'archive_error_string',c.c_char_p,P)
  addpass=bind(lib,'archive_read_add_passphrase',I,P,c.c_char_p)
  encrypted=bind(lib,'archive_entry_is_encrypted',I,P)
  passwords={}
  class PasswordRequired(Exception): pass
  def walk_archive(src,callback):
   a=new()
   if not a: raise OSError('Unable to initialize archive reader')
   def check(rc):
    if rc<0:
     msg=(error(a) or b'Invalid archive').decode(errors='replace')
     if any(x in msg.lower() for x in ('passphrase','password')): raise PasswordRequired()
     raise OSError(msg)
   try:
    support(a); formats_all(a)
    if src in passwords: check(addpass(a,passwords[src].encode('utf-8')))
    check(op(a,os.fsencode(src),1024*1024)); e=P()
    while True:
     checkpoint(j); rc=nxt(a,c.byref(e))
     if rc==1: break
     check(rc); raw=os.fsdecode(pathname(e) or b''); typ=ftype(e); size=esize(e)
     if raw.startswith('/') or '\\' in raw or any(x=='..' for x in raw.split('/')) or hard(e) or sym(e) or typ not in (stat.S_IFREG,stat.S_IFDIR): raise OSError('Unsafe or unsupported archive item: '+raw)
     parts=[x for x in raw.split('/') if x not in ('','.')] 
     if not parts:
      if typ==stat.S_IFDIR: continue
      raise OSError('Invalid archive item name')
     if size<0: raise OSError('Unknown archive item size')
     if encrypted(e)>0 and src not in passwords: raise PasswordRequired()
     callback(a,parts,typ,size,check)
   finally: close(a)
  plans=[]
  buf=c.create_string_buffer(1024*1024)
  planned_files=set()
  for src in items:
   def validate(a,parts,typ,size,check):
    if src in passwords and typ==stat.S_IFREG:
     while True:
      checkpoint(j); n=read(a,buf,len(buf)); check(n)
      if not n: break
   while True:
    try: walk_archive(src,validate); break
    except PasswordRequired:
     j['password_retry']=src in passwords; j['password_value']=None; j['password_event']=threading.Event(); j['phase']='password'
     while not j['password_event'].wait(.1): checkpoint(j)
     checkpoint(j); passwords[src]=j.pop('password_value'); j['phase']='scan'

   suffix=archive_suffix(src); name=os.path.basename(src)[:-len(suffix)]
   if name in ('','.','..'): raise OSError('Invalid archive name')
   dst=dest; seen=set()
   if os.path.lexists(dst) and kind(dst)!='dir': raise OSError('Different item types: '+dst)
   def inspect(a,parts,typ,size,check):
    rel='/'.join(parts)
    if rel in seen and typ!=stat.S_IFDIR: raise OSError('Duplicate archive item: '+rel)
    seen.add(rel); j['total']+=1; j['size']+=size if typ==stat.S_IFREG else 0
    target=dst
    for part in parts:
     target=os.path.join(target,part)
     if os.path.lexists(target):
      k=kind(target); expected='file' if target==os.path.join(dst,*parts) and typ==stat.S_IFREG else 'dir'
      if k!=expected: raise OSError('Different or unsafe item type: '+target)
      if expected=='file': j['remaining_conflicts']+=1
    if typ==stat.S_IFREG:
     if rel in planned_files and not os.path.lexists(os.path.join(dst,*parts)): j['remaining_conflicts']+=1
     planned_files.add(rel)
   walk_archive(src,inspect); plans.append((src,dst))
  for parent in {os.path.dirname(d) for _,d in plans}: space_check(parent,j['size'])
  j['phase']='run'; buf=c.create_string_buffer(1024*1024)
  for src,dst in plans:
   if not os.path.lexists(dst): os.mkdir(dst)
   if kind(dst)!='dir': raise OSError('Unsafe destination')
   def extract(a,parts,typ,size,check):
    target=dst; j['name']=parts[-1]
    for part in (parts if typ==stat.S_IFDIR else parts[:-1]):
     target=os.path.join(target,part)
     if not os.path.lexists(target): os.mkdir(target)
     if kind(target)!='dir': raise OSError('Unsafe destination')
    if typ==stat.S_IFDIR: j['count']+=1; return
    target=os.path.join(target,parts[-1]); replace=False
    with tempfile.TemporaryDirectory(prefix='.fm-',dir=os.path.dirname(target)) as tmp:
     stage=os.path.join(tmp,parts[-1])
     with open(stage,'xb') as out:
      while True:
       checkpoint(j); n=read(a,buf,len(buf)); check(n)
       if not n: break
       out.write(buf.raw[:n]); j['bytes']+=n
     if os.path.lexists(target):
      if kind(target)!='file': raise OSError('Unsafe destination')
      if conflict_decision(stage,target,j)=='skip': j['count']+=1; return
      replace=True
     checkpoint(j)
     if replace: os.replace(stage,target)
     else: rename_safe(stage,target)
    j['count']+=1
   walk_archive(src,extract)
 def duplicate_name(src,dest):
  name=os.path.basename(src)
  suffix=archive_suffix(name) if kind(src)=='file' else None
  if suffix is None:
   if kind(src)=='file' and not name.startswith('.'):
    stem,ext=os.path.splitext(name)
   else: stem,ext=name,''
  else: stem,ext=name[:-len(suffix)],name[-len(suffix):]
  # A copy of "name (2).ext" becomes "name (3).ext".
  match=re.search(r' \((\d+)\)$',stem)
  start=2
  if match:
   start=max(2,int(match.group(1))+1)
   stem=stem[:match.start()]
  number=start
  while True:
   candidate=os.path.join(dest,f'{stem} ({number}){ext}')
   if not os.path.lexists(candidate): return candidate
   number+=1
 def start_job(mode,items,dest=None):
  global job,notice
  if job is not None: return
  if (mode in ('Delete','Move') and any(protected_item(p) for p in items)) or (mode in ('Copy','Move') and root_folder(dest)): root_warning(); return
  if mode in ('Compress','Extract') and protected_item(dest[1] if mode=='Compress' else dest): root_warning(); return
  set_notice(''); gate=threading.Event(); gate.set()
  j=dict(mode=mode,gate=gate,stop=threading.Event(),commit_lock=threading.Lock(),phase='scan',name='Preparing...',count=0,total=0,bytes=0,size=0,error='',done=False,result='',decision=None,policy=None,skipped=0,skipped_bytes=0,conflict=None,conflict_choice=0,conflict_options=(),remaining_conflicts=0,answer=threading.Event())
  job=j
  def worker():
   try:
    if mode in ('Compress','Extract'):
     archive_worker(mode,items,dest,j); j['result']='Operation completed'; return
    pairs=[]; collisions=0
    for src in items:
     checkpoint(j)
     if mode!='Delete':
      dst=os.path.join(dest,os.path.basename(src))
      if os.path.realpath(src)==os.path.realpath(dst):
       if mode=='Copy': dst=duplicate_name(src,dest)
       else: raise OSError('Item is already in this location')
      if kind(src)=='dir' and inside(dst,src): raise OSError('Unable to paste a folder into itself or its subfolders')
      collisions+=plan(src,dst,j); pairs.append((src,dst))
     count,size=scan(src,j); j['total']+=count; j['size']+=size
    if mode!='Delete':
     checkpoint(j)
     space=os.statvfs(dest)
     if j['size']>space.f_bavail*(space.f_frsize or space.f_bsize):
      raise OSError(errno.ENOSPC,os.strerror(errno.ENOSPC),dest)
    j['remaining_conflicts']=collisions
    j['phase']='run'
    if mode=='Delete':
     for p in items: delete_tree(p,j)
    else:
     completed=[]
     for src,dst in pairs:
      if transfer(src,dst,j): completed.append(src)
     checkpoint(j)
     if mode=='Move':
      while True:
       checkpoint(j)
       with j['commit_lock']:
        if not j['gate'].is_set(): continue
        if j['stop'].is_set(): raise Cancelled()
        j['phase']='commit'; break
      for src in completed:
       remove_item(src)
    j['result']='Operation completed'
   except Cancelled: j['result']='Operation canceled'
   except Exception as e: j['error']=operation_error(e); j['result']='Operation failed'; print(repr(e),flush=True)
   finally: j['done']=True
  j['thread']=threading.Thread(target=worker); j['thread'].start()
 def paste():
  global pending
  if not pending: return
  mode,items=pending
  if root_folder(paths[active]) or (mode=='Move' and any(protected_item(p) for p in items)): root_warning(); return
  pending=None
  if mode=='Move' and any(os.path.realpath(src)==os.path.realpath(os.path.join(paths[active],os.path.basename(src))) for src in items):
   ask('Item is already in this location',lambda:None); return
  start_job(mode,items,paths[active])
 def delete_selected():
  items=targets()
  if any(protected_item(p) for p in items): root_warning(); return
  if items: ask('DELETE ITEM?' if len(items)==1 else 'DELETE ITEMS?',lambda:start_job('Delete',items),lambda:None,default=1)
  else: set_notice('No items selected')
 def cancel_job(j):
  j['stop'].set(); j['gate'].set(); j['answer'].set()
 def job_action(k):
  j=job
  if j['done'] or j['stop'].is_set(): return
  if j['phase']=='confirm':
   if j['answer'].is_set(): return
   n=j['conflict_choice']
   options=j['conflict_options']
   if len(options)==3 and k in ('left','right') and n in (0,1): j['conflict_choice']=0 if k=='left' else 1
   elif len(options)==3 and k=='up': j['conflict_choice']=1 if n==2 else n
   elif len(options)==3 and k=='down': j['conflict_choice']=2
   elif len(options)==5 and k in ('left','right') and n<4: j['conflict_choice']=n//2*2+(k=='right')
   elif len(options)==5 and k=='up': j['conflict_choice']=3 if n==4 else n-2 if n>=2 else n
   elif len(options)==5 and k=='down': j['conflict_choice']=n+2 if n<2 else 4
   elif k in ('open','back','exit'):
    j['decision']=options[n] if k=='open' else 'cancel'
    j['answer'].set()
   return
  if k in ('open','back','exit'):
   with j['commit_lock']:
    if j['phase']=='commit' or j['done']: return
    j['gate'].clear()
   ask('CANCEL OPERATION?',lambda:cancel_job(j),lambda:j['gate'].set(),default=1)
 def update_job():
  global job,notice,dirty
  if job is None: return
  j=job
  if j['phase']=='password' and not j['done'] and not j['stop'].is_set() and keyboard is None and dialog is None and not j['password_event'].is_set():
   def submit_password(value):
    if not value: return 'Enter a password.'
    j['password_value']=value; j['password_event'].set()
   def abort_password(): cancel_job(j); j['password_event'].set()
   def prompt_password(): open_keyboard('ENTER PASSWORD','',submit_password,abort_password)
   if j['password_retry']: ask('Incorrect password',prompt_password)
   else: prompt_password()
  if j['done'] and dialog is None:
   j['thread'].join(); job=None; refresh_all(); marked.clear(); set_notice(j['result']); dirty=True
   if search is not None and search.get('ready'):
    search['results']=[(p,d) for p,d in search['results'] if os.path.lexists(p)]
    search['index']=max(0,min(search['index'],len(search['results'])-1)); search['offset']=max(0,min(search['offset'],search['index']))
   if j['error']:
    set_notice(''); ask(j['error'],lambda:None)
 def smooth(obj,key,target,duration,ease=False):
  now=time.monotonic(); old=obj.get(key)
  if old is None: old=(target,target,now)
  start,end,stamp=old; f=min(1,max(0,(now-stamp)/duration)); f=1-(1-f)**3 if ease else f; value=start+(end-start)*f
  if end!=target: obj[key]=(value,target,now); return value
  obj[key]=(end,end,stamp) if now-stamp>=duration else old; return value
 def draw_job():
  j=job; dim()
  preparing=j['phase']=='scan'; count=j['count']; total=j['total']; size=j['size']; done=j['bytes']
  ratio=0 if preparing else min(1,count/max(1,total)) if j['mode']=='Delete' or not size else min(.99 if count<total else 1,(done+j['skipped_bytes'])/size)
  title={'Copy':'COPYING...','Move':'MOVING...','Delete':'DELETING...','Compress':'COMPRESSING...','Extract':'EXTRACTING...'}[j['mode']]
  if 'layout_inner' not in j: j['layout_inner']=min(904,max(320,measured_width(title,28),measured_width('Preparing...',26)+20+measured_width('100%',24),measured_width('FINALIZING...', (26,'bold'))+40,measured_width('999999999999 / 999999999999 items',25)+(0 if j['mode']=='Delete' else 20+measured_width('999.99 GB / 999.99 GB',24))))
  inner=j['layout_inner']
  left=(1024-inner)//2; right=left+inner
  name=middle_text('Preparing...' if preparing else j['name'],26,inner-measured_width('100%',24)-20)
  counter=f'{count} / {total} '+('item' if total==1 else 'items')
  lower=counter if j['mode']=='Delete' else amount(done)+' / '+amount(size)
  th=visible_height(title,28); nh=max(visible_height('Ágj',26),visible_height('100%',24)); lh=max(visible_height('Ágj',24),visible_height('Ágj',25))
  h=40+th+40+nh+20+20+20+lh+40+80+40; top=(768-h)//2
  box(left-40,top,inner+80,h,10,card)
  y=top+40; optical(title,512,y+th//2,28,align='center'); y+=th+40
  stable(name,left,y+nh//2,26); stable(f'{int(ratio*100)}%',right,y+nh//2,24,align='right',reference_size=26); y+=nh+20
  audio_progress_shape(left,y,inner,20,track); audio_progress_shape(left,y,inner*min(ratio,smooth(j,'visual_ratio',ratio,.25)),20,white,191); y+=20+20
  stable(lower,left,y+lh//2,24,reference_size=25)
  if j['mode']!='Delete': stable(counter,right,y+lh//2,25,white,'right')
  y+=lh+40
  committing=j['phase']=='commit'; stopping=j['stop'].is_set()
  box(352,y,320,80,10,disabled_bg if committing or stopping else selection)
  optical('FINALIZING...' if committing else 'CANCELING...' if stopping else 'CANCEL',512,y+40,(26,'bold'),(128,128,128) if committing or stopping else (0,0,0),'center')
 search=None
 def begin_search():
  def commit(q):
   global search,notice
   set_notice(''); state=dict(query=q,base=paths[active],results=[],count=0,current=paths[active],stop=threading.Event(),done=False,error='',index=0,offset=0,truncated=False,skipped=0,menu=False,choice=0,temporary=None)
   search=state
   def worker():
    try:
     stack=[state['base']]; needle=q.casefold()
     while stack and not state['stop'].is_set():
      folder=stack.pop(); state['current']=folder
      try:
       with os.scandir(folder) as it:
        for e in it:
         if state['stop'].is_set(): break
         state['count']+=1
         if e.path in ('/proc','/sys','/dev','/run'): continue
         try:
          d=e.is_dir(follow_symlinks=False)
          if d: stack.append(e.path)
          if needle in e.name.casefold():
           state['results'].append((e.path,d))
           if len(state['results'])>=5000: state['truncated']=True; return
         except OSError: state['skipped']+=1
      except OSError as e:
       if folder==state['base']: raise
       state['skipped']+=1
    except Exception as e: state['error']=operation_error(e); print(repr(e),flush=True)
    finally: state['done']=True
   state['thread']=threading.Thread(target=worker,daemon=True); state['thread'].start()
  open_keyboard('SEARCH','',commit)
 def update_search():
  global search,dirty,notice
  if search is None or not search['done'] or search.get('ready'): return
  q=search; q['thread'].join(); dirty=True
  if q['stop'].is_set(): search=None; set_notice('Operation canceled')
  elif q['error']: search=None; ask(q['error'],lambda:None)
  else: q['ready']=True
 def search_selected():
  q=search
  return q['results'][q['index']][0] if q and q['results'] else None
 def search_open_location(p):
  global search
  search=None
  parent=os.path.dirname(p)
  navigate(parent)
  if paths[active]==parent:
   for n,e in enumerate(entries[active]):
    if e[0]==os.path.basename(p):
     selected[active]=n; offsets[active]=max(0,n-VISIBLE_ROWS+1); break
 def search_action(k):
  global search,pending,dirty
  q=search
  if not q.get('ready'):
   if k in ('open','back','exit'): q['stop'].set()
   return
  if q.get('temporary') is not None:
   if k in ('back','exit'):
    if paths[active]==q['temporary']:
     q['temporary']=None
     if q.get('origin') is not None:
      paths[active],entries[active],selected[active],offsets[active],readable[active]=q.pop('origin')
    else:
     parent=os.path.dirname(paths[active]); navigate(parent)
     if paths[active]==q['temporary']:
      q['temporary']=None
      if q.get('origin') is not None:
       paths[active],entries[active],selected[active],offsets[active],readable[active]=q.pop('origin')
    return
   if k=='open':
    if entries[active]: open_view(os.path.join(paths[active],entries[active][selected[active]][0]))
    return
   if k in ('up','down','pageup','pagedown'):
    if entries[active] and k in ('up','down'):
     selected[active]=(selected[active]+(-1 if k=='up' else 1))%len(entries[active])
    else:
     selected[active]=max(0,min(len(entries[active])-1,selected[active]+{'up':-1,'down':1,'pageup':-10,'pagedown':10}[k]))
    offsets[active]=max(0,min(selected[active],max(offsets[active],selected[active]-VISIBLE_ROWS+1)))
   return
  if q.get('menu'):
   labels=menu_labels(); q['choice']=min(q['choice'],len(labels)-1)
   if k in ('up','down'): q['choice']=(q['choice']+(-1 if k=='up' else 1))%len(labels)
   elif k in ('back','exit','menu'): q['menu']=False
   elif k=='open':
    label=labels[q['choice']]; p=search_selected(); q['menu']=False
    if not p: return
    if label=='Open': search_action('open')
    elif label=='Open location': search_open_location(p)
    elif label=='Rename':
     q['menu']=True; begin_name(True); q['menu']=False
    elif label in ('Move','Copy'): queue_transfer(label,[p])
    elif label=='Delete':
     q['menu']=True; delete_selected(); q['menu']=False
    elif label=='Compress':
     q['menu']=True; compress_selected(); q['menu']=False
    elif label=='Extract': extract_selected([p])
   return
  if k in ('back','exit'): search=None; return
  if k=='menu' and q['results']: q['menu']=True; q['choice']=0; return
  if k in ('up','down','pageup','pagedown'):
   if q['results'] and k in ('up','down'):
    q['index']=(q['index']+(-1 if k=='up' else 1))%len(q['results'])
   else:
    q['index']=max(0,min(len(q['results'])-1,q['index']+{'up':-1,'down':1,'pageup':-10,'pagedown':10}[k]))
   q['offset']=max(0,min(q['index'],max(q['offset'],q['index']-9)))
  if k=='open' and q['results']:
   p,d=q['results'][q['index']]
   if not os.path.lexists(p): ask('Item not found',lambda:None); return
   if d:
    q['origin']=(paths[active],entries[active],selected[active],offsets[active],readable[active])
    q['temporary']=p; navigate(p)
    if paths[active]!=p: q['temporary']=None; q.pop('origin',None)
   else: open_view(p)
 def draw_search():
  q=search
  if not q.get('ready'):
   dim()
   title='SEARCHING...'; scanned=str(q['count'])+(' item scanned' if q['count']==1 else ' items scanned')
   n=len(q['results']); results=str(n)+('+' if q['truncated'] else '')+(' result' if n==1 else ' results')
   if 'layout_inner' not in q: q['layout_inner']=min(904,max(320,measured_width(title,28),measured_width(q['base'],26),measured_width('999999999999 items scanned',24)+20+measured_width('999999999999+ results',25)))
   inner=q['layout_inner']
   left=(1024-inner)//2; right=left+inner
   current=middle_text(q['current'],26,inner)
   th=visible_height(title,28); nh=visible_height('Ágj',26); lh=max(visible_height('Ágj',24),visible_height('Ágj',25))
   h=40+th+40+nh+20+20+20+lh+40+80+40; top=(768-h)//2
   box(left-40,top,inner+80,h,10,card); y=top+40
   optical(title,512,y+th//2,28,align='center'); y+=th+40
   stable(current,512,y+nh//2,26,align='center'); y+=nh+20
   segment=round(inner*.3); audio_progress_shape(left,y,inner,20,track); audio_progress_shape(left+int((time.monotonic()*240)%max(1,inner-segment)),y,segment,20,white,191); y+=40
   stable(scanned,left,y+lh//2,24,reference_size=25); stable(results,right,y+lh//2,25,align='right'); y+=lh+40
   box(352,y,320,80,10,selection); optical('CANCEL',512,y+40,(26,'bold'),(0,0,0),'center'); return
  if q.get('temporary') is not None: return
  color(r,0,0,0,255); clear(r)
  n=len(q['results']); count=str(n)+('+' if q['truncated'] else '')+(' item found' if n==1 else ' items found')
  header=fit('Search results for "'+q['query']+'"',HEADER_FONT,984-measured_width(count,HEADER_SIDE)-20)
  header_text(header,20,HEADER_LINE//2,HEADER_FONT)
  header_text(count,1004,HEADER_LINE//2,HEADER_SIDE,white,'right')
  box(20,HEADER_LINE,984,1,0,track)
  if not n: optical('No results found',512,(CONTENT_TOP+748)//2,30,white,'center')
  for i,(p,d) in enumerate(q['results'][q['offset']:q['offset']+10]):
   span=748-CONTENT_TOP+4; y=CONTENT_TOP+i*span//10; row_h=(i+1)*span//10-i*span//10-4
   sel=q['index']==q['offset']+i; bg=selection if sel else (0,0,0)
   fg=(0,0,0) if sel else white; muted=fg
   if sel: box(20,y,984,row_h,10,bg)
   icon='folder' if d else media_kind(p)
   draw_file_icon(icon,61,y+row_h//2,42,tint(fg,bg))
   sizes=q.setdefault('display_sizes',{})
   if p not in sizes:
    try: sizes[p]='Folder' if d else amount(os.stat(p).st_size)
    except OSError: sizes[p]='N/A'
   size=sizes[p]
   width=max(0,984-102-measured_width(size,21)-20)
   name=middle_text(os.path.basename(p),27,width); path=fit_path(os.path.dirname(p),21,width)
   nh=visible_height('Ágj',27); ph=visible_height('Ágj',21); gap=4
   top=y+(row_h-nh-ph-gap)/2
   stable(name,102,top+nh/2,27,fg)
   stable(path,102,top+nh+gap+ph/2,21,muted)
   stable(size,984,y+row_h/2,21,muted,'right')
  if q.get('menu'):
   dim(); draw_context_menu(menu_labels(),q['choice'])
 viewer=None; script_choice=None; file_choice=None; video_choice=None; save_choice=None; image_lib=None
 def svg_dimensions(f):
  # Stop at the root element, without parsing the drawing or expanding entities.
  from xml.parsers import expat
  class RootFound(Exception): pass
  root={}
  parser=expat.ParserCreate(namespace_separator=' ')
  def start(name,attrs):
   if name.split(' ')[-1]=='svg': root.update(attrs)
   raise RootFound()
  def deny(*args): raise RootFound()
  parser.StartElementHandler=start; parser.EntityDeclHandler=deny
  parser.ExternalEntityRefHandler=lambda *args:0
  f.seek(0)
  try: parser.Parse(f.read(65536),False)
  except (RootFound,expat.ExpatError): pass
  if not root: return None
  def length(value):
   m=re.fullmatch(r'\s*([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?)\s*(px|in|cm|mm|pt|pc|q)?\s*',value or '',re.I)
   if not m: return None
   n=float(m[1])*{'':1,'px':1,'in':96,'cm':96/2.54,'mm':96/25.4,'pt':96/72,'pc':16,'q':96/101.6}[(m[2] or '').lower()]
   return n if math.isfinite(n) else None
  w=length(root.get('width')); h=length(root.get('height'))
  try:
   vb=[float(x) for x in re.split(r'[\s,]+',root.get('viewBox','').strip())]
   vw,vh=vb[2:] if len(vb)==4 and all(math.isfinite(x) for x in vb) else (0,0)
  except ValueError: vw=vh=0
  if vw>0 and vh>0:
   if w is None and h is None: w,h=vw,vh
   elif w is None: w=h*vw/vh
   elif h is None: h=w*vh/vw
  if w is None or h is None or not math.isfinite(w) or not math.isfinite(h): return None
  return math.ceil(w),math.ceil(h)
 def jxl_size(raw):
  if raw[:2]!=b'\xff\x0a': return None
  data=int.from_bytes(raw[2:],'little'); bits=8*(len(raw)-2); pos=0
  def read(n):
   nonlocal pos
   if pos+n>bits: raise ValueError('Short JXL size header')
   v=(data>>pos)&((1<<n)-1); pos+=n; return v
  try:
   small=read(1)
   def dimension(): return 8*(1+read(5)) if small else 1+read((9,13,18,30)[read(2)])
   h=dimension(); ratio=read(3)
   if ratio:
    a,b=((1,1),(6,5),(4,3),(3,2),(16,9),(5,4),(2,1))[ratio-1]; w=h*a//b
   else: w=dimension()
   return w,h
  except ValueError: return None
 def bmff_boxes(f,start,end):
  # Bound metadata traversal, not the media payload; skip large boxes by seek.
  for _ in range(4096):
   if start+8>end: return
   f.seek(start); q=f.read(8); n=int.from_bytes(q[:4],'big'); typ=q[4:]; head=8
   if n==1: n=int.from_bytes(f.read(8),'big'); head=16
   elif n==0: n=end-start
   if n<head or start+n>end: return
   yield typ,start+head,start+n
   start+=n
 def bmff_image_size(f,size,ext):
  if ext=='.jxl':
   for typ,a,z in bmff_boxes(f,0,size):
    if typ==b'jxlc': f.seek(a); return jxl_size(f.read(min(16,z-a)))
    if typ==b'jxlp' and z-a>=6:
     f.seek(a); index=int.from_bytes(f.read(4),'big')&0x7fffffff
     if index==0: return jxl_size(f.read(min(16,z-a-4)))
   return None
  # AVIF still images: accept only unambiguous ispe dimensions. Tiled,
  # animated or mixed-resolution items use the decoder's ffprobe metadata.
  for typ,a,z in bmff_boxes(f,0,size):
   if typ==b'ftyp':
    if z-a>65536: return None
    f.seek(a); brands=f.read(z-a)
    if brands[:4]==b'avis' or any(brands[i:i+4]==b'avis' for i in range(8,len(brands),4)): return None
    break
  for typ,a,z in bmff_boxes(f,0,size):
   if typ!=b'meta' or z-a<4: continue
   for typ2,b,e in bmff_boxes(f,a+4,z):
    if typ2!=b'iprp': continue
    for typ3,d,g in bmff_boxes(f,b,e):
     if typ3!=b'ipco': continue
     dims=set()
     for typ4,i,j in bmff_boxes(f,d,g):
      if typ4==b'ispe' and j-i>=12:
       f.seek(i+4); q=f.read(8); dims.add((int.from_bytes(q[:4],'big'),int.from_bytes(q[4:],'big')))
     if len(dims)==1: return next(iter(dims))
  return None
 def extra_image_dimensions(f,b,ext):
  le=lambda v:int.from_bytes(v,'little'); be=lambda v:int.from_bytes(v,'big')
  size=os.fstat(f.fileno()).st_size
  # TIFF / BigTIFF: first IFD, bounded entry count, inline scalar tags.
  if b[:4] in (b'II*\x00',b'MM\x00*',b'II+\x00',b'MM\x00+'):
   order='little' if b[:2]==b'II' else 'big'; num=lambda x:int.from_bytes(x,order)
   big=num(b[2:4])==43
   if big and b[4:8]!=(b'\x08\x00\x00\x00' if order=='little' else b'\x00\x08\x00\x00'): return None
   off=num(b[8:16] if big else b[4:8]); ns=8 if big else 2; es=20 if big else 12; vs=8 if big else 4
   if off<8 or off+ns>size: return None
   f.seek(off); n=num(f.read(ns)); dims={}
   if n>4096 or off+ns+n*es>size: return None
   for _ in range(n):
    e=f.read(es); tag=num(e[:2]); typ=num(e[2:4]); count=num(e[4:es-vs]); unit={3:2,4:4,16:8}.get(typ,0)
    if tag in (256,257) and count==1 and unit and unit<=vs: dims[tag]=num(e[es-vs:es-vs+unit])
    if len(dims)==2: return dims[256],dims[257]
  if ext!='.tga' and b[:4] in (b'\x00\x00\x01\x00',b'\x00\x00\x02\x00'):
   n=le(b[4:6]); f.seek(6); w=h=0
   if not 0<n<=1024 or 6+n*16>size: return None
   for _ in range(n):
    e=f.read(16); w=max(w,e[0] or 256); h=max(h,e[1] or 256)
   return w,h
  if ext=='.pcx' and len(b)>=12 and b[0]==10 and b[2] in (0,1):
   return le(b[8:10])-le(b[4:6])+1,le(b[10:12])-le(b[6:8])+1
  if ext=='.tga' and len(b)>=18 and b[1] in (0,1) and b[2] in (1,2,3,9,10,11) and b[16] in (8,15,16,24,32):
   return le(b[12:14]),le(b[14:16])
  if b[:2] in (b'P1',b'P2',b'P3',b'P4',b'P5',b'P6') and b[2:3].isspace():
   f.seek(0); raw=f.read(65536); tokens=re.finditer(rb'#[^\r\n]*|[^\s#]+',raw)
   words=(m.group() for m in tokens if not m.group().startswith(b'#'))
   next(words,None); w=next(words,b''); h=next(words,b'')
   if w.isdigit() and h.isdigit() and len(w)<12 and len(h)<12: return int(w),int(h)
  if ext=='.xpm':
   f.seek(0); raw=f.read(65536); m=re.search(rb'"\s*(\d{1,10})\s+(\d{1,10})\s+\d+\s+\d+',raw)
   if m: return int(m[1]),int(m[2])
  if ext=='.svg': return svg_dimensions(f)
  if b[:4]==b'\xff\x4f\xff\x51' and len(b)>=32: # raw JPEG 2000 SIZ marker
   return be(b[8:12])-be(b[16:20]),be(b[12:16])-be(b[20:24])
  if b[:12]==b'\x00\x00\x00\x0cjP  \r\n\x87\n':
   # JP2 header box contains image height and width.
   def boxes(start,end,depth=0):
    while start+8<=end and start<4*1024*1024:
     f.seek(start); q=f.read(8); n=be(q[:4]); typ=q[4:]; head=8
     if n==1: n=be(f.read(8)); head=16
     elif n==0: n=end-start
     if n<head or start+n>end: return None
     if typ==b'jp2h' and not depth:
      result=boxes(start+head,start+n,1)
      if result: return result
     elif typ==b'ihdr' and depth and n>=head+8:
      f.seek(start+head); q=f.read(8); return be(q[4:8]),be(q[:4])
     start+=n
   return boxes(0,size)
  if b[:2]==b'\xff\x0a': return jxl_size(b)
  if ext in ('.avif','.jxl'): return bmff_image_size(f,size,ext)
  return None
 def image_dimensions(p):
  # Read bounded headers; unknown or unusual variants use the existing probe.
  with open(p,"rb") as f:
   b=f.read(32)
   le=lambda v:int.from_bytes(v,"little")
   be=lambda v:int.from_bytes(v,"big")
   if b[:8]==b"\x89PNG\r\n\x1a\n" and b[12:16]==b"IHDR" and len(b)>=24: return be(b[16:20]),be(b[20:24])
   if b[:6] in (b"GIF87a",b"GIF89a") and len(b)>=10: return le(b[6:8]),le(b[8:10])
   if b[:2]==b"BM" and len(b)>=26:
    dib=le(b[14:18])
    if dib==12: return le(b[18:20]),le(b[20:22])
    if dib>=40: return int.from_bytes(b[18:22],"little",signed=True),abs(int.from_bytes(b[22:26],"little",signed=True))
   if b[:4]==b"RIFF" and b[8:12]==b"WEBP":
    if b[12:16]==b"VP8X" and len(b)>=30: return 1+le(b[24:27]),1+le(b[27:30])
    if b[12:16]==b"VP8L" and b[20:21]==b"\x2f" and len(b)>=25:
     v=le(b[21:25]); return 1+(v&16383),1+((v>>14)&16383)
    if b[12:16]==b"VP8 " and b[23:26]==b"\x9d\x01\x2a" and len(b)>=30: return le(b[26:28])&16383,le(b[28:30])&16383
   if b[:2]==b"\xff\xd8":
    f.seek(2)
    while f.tell()<4*1024*1024:
     if f.read(1)!=b"\xff": break
     m=f.read(1)
     while m==b"\xff": m=f.read(1)
     if not m or m in (b"\xda",b"\xd9",b"\x00"): break
     if m==b"\x01" or 0xd0<=m[0]<=0xd7: continue
     n=be(f.read(2))
     if n<2: break
     if m[0] in (0xc0,0xc1,0xc2,0xc3,0xc5,0xc6,0xc7,0xc9,0xca,0xcb,0xcd,0xce,0xcf):
      q=f.read(5)
      if n>=8 and len(q)==5: return be(q[3:5]),be(q[1:3])
      break
     f.seek(n-2,1)
   return extra_image_dimensions(f,b,os.path.splitext(p)[1].lower())
 image_ext=set('png jpg jpeg jpe bmp gif webp tif tiff tga ico cur pcx pnm ppm pgm pbm xpm svg jp2 j2k jxl avif'.split())
 video_ext=set('mp4 mkv avi mov webm m4v mpg mpeg ts m2ts 3gp flv wmv ogv'.split())
 audio_ext=set('mp3 wav flac ogg oga opus aac m4a alac wma aif aiff ac3 wv ape mod xm s3m it mid midi amr mp2'.split())
 text_ext=set('txt log ini cfg conf xml json yaml yml csv md py lua html css js c cpp h'.split())
 def media_kind(p,known_dir=None):
  # A directory listing already knows the entry type. Opening an item
  # without that hint still checks the current filesystem state.
  if (os.path.isdir(p) if known_dir is None else known_dir): return 'folder'
  if is_archive(p): return 'archive'
  return extension_kind(os.path.splitext(p)[1].lower().lstrip('.'))
 @lru_cache(maxsize=256)
 def extension_kind(ext):
  return 'script' if ext=='sh' else 'image' if ext in image_ext else 'audio' if ext in audio_ext else 'video' if ext in video_ext else 'text' if ext in text_ext else 'file'
 GIF_MEMORY_LIMIT=64*1024*1024
 class ImageAnimation(c.Structure):
  _fields_=[('w',I),('h',I),('count',I),('frames',c.POINTER(P)),('delays',c.POINTER(I))]
 def gif_memory_budget():
  budget=GIF_MEMORY_LIMIT
  try:
   with open('/proc/meminfo') as f:
    for line in f:
     if line.startswith('MemAvailable:'):
      budget=min(budget,max(0,int(line.split()[1])*1024-48*1024*1024)//2); break
  except (OSError,ValueError): pass
  return budget
 def gif_frame_delays(p,dims,budget):
  # Walk GIF blocks without decoding. First frame must be safe even if the
  # animation exceeds the budget; later invalid/large frames permit static fallback.
  w,h=dims; delays=[]; frame_bytes=w*h*4+4096; first_safe=False
  try:
   with open(p,'rb') as f:
    length=os.fstat(f.fileno()).st_size; head=f.read(13)
    if len(head)!=13 or head[:6] not in (b'GIF87a',b'GIF89a'): raise ValueError('Invalid GIF header')
    le=lambda q:int.from_bytes(q,'little')
    if (le(head[6:8]),le(head[8:10]))!=dims: raise ValueError('Invalid GIF dimensions')
    if head[10]&128: f.seek(3*(2**((head[10]&7)+1)),1)
    def blocks():
     while True:
      q=f.read(1)
      if not q: return False
      if not q[0]: return True
      if f.tell()+q[0]>length: return False
      f.seek(q[0],1)
    delay=None
    while f.tell()<length:
     q=f.read(1)
     if q==b'\x3b':
      if first_safe: return delays
      break
     if q==b'\x21':
      label=f.read(1)
      if label==b'\xf9':
       control=f.read(6)
       if len(control)!=6 or control[0]!=4 or control[-1]!=0: break
       delay=le(control[2:4])*10
      elif not label or not blocks(): break
     elif q==b'\x2c':
      d=f.read(9)
      if len(d)!=9: break
      x,y,a,b=(le(d[i:i+2]) for i in (0,2,4,6))
      if min(a,b)<=0 or x+a>w or y+b>h: break
      first_safe=True
      if length>64*1024*1024 or len(delays)>=4096 or (len(delays)+5)*frame_bytes>budget: return []
      delays.append(delay); delay=None
      if d[8]&128: f.seek(3*(2**((d[8]&7)+1)),1)
      if not f.read(1) or not blocks(): break
     else: break
  except OSError:
   if not first_safe: raise
  if not first_safe: raise ValueError('Invalid or oversized GIF frame')
  return []
 def load_gif_animation(p,dims):
  budget=gif_memory_budget(); delays=gif_frame_delays(p,dims,budget); count=len(delays)
  if count<2: return None,None
  anim=None
  try:
   load=bind(image_lib,'IMG_LoadAnimation',c.POINTER(ImageAnimation),c.c_char_p)
   release=bind(image_lib,'IMG_FreeAnimation',None,c.POINTER(ImageAnimation))
   anim=load(os.fsencode(p))
   if not anim: return None,None
   a=anim.contents
   if (a.w,a.h)!=dims or a.count!=count or not a.frames or not a.delays: return None,None
   ends=[]; total=0
   for i in range(count):
    if not a.frames[i]: return None,None
    # Respect the encoded positive delays; for unspecified/zero delays
    # use SDL_image's default to avoid a zero-length loop.
    total+=max(1,delays[i] or a.delays[i]); ends.append(total)
   tx=texture(r,a.frames[0])
   if not tx: return None,None
   result=dict(animation=anim,animation_ends=ends,animation_start=time.monotonic(),animation_frame=0)
   anim=None; return tx,result
  except (AttributeError,OSError,ValueError): return None,None
  finally:
   if anim: release(anim)
 def update_gif():
  global dirty
  v=viewer
  if v is None or not v.get('animation'): return
  ends=v['animation_ends']; elapsed=(time.monotonic()-v['animation_start'])*1000
  index=bisect.bisect_right(ends,elapsed%ends[-1])
  if index==v['animation_frame']: return
  tx=texture(r,v['animation'].contents.frames[index])
  if tx:
   destroy(v['texture']); v['texture']=tx; v['animation_frame']=index; dirty=True
  else:
   # Fall back to first frame, or retain last valid texture if upload fails.
   tx=texture(r,v['animation'].contents.frames[0])
   if tx: destroy(v['texture']); v['texture']=tx
   bind(image_lib,'IMG_FreeAnimation',None,c.POINTER(ImageAnimation))(v.pop('animation')); dirty=True
 def close_view():
  global viewer
  v=viewer; viewer=None
  if not v: return
  if v.get('stream'): v['stream'].close()
  if v.get('texture'): destroy(v['texture'])
  if v.get('animation'): bind(image_lib,'IMG_FreeAnimation',None,c.POINTER(ImageAnimation))(v['animation'])
  if v.get('music'):
   v['mix'].Mix_HaltMusic(); v['mix'].Mix_FreeMusic(v['music']); v['mix'].Mix_CloseAudio(); v['mix'].Mix_Quit()
 EDITOR_LIMIT=10*1024*1024
 EDITOR_LIMIT_MESSAGE="FILE EDITING NOT SUPPORTED"
 def open_view(p,mode=None):
  global viewer,script_choice,file_choice,video_choice,image_lib
  close_view(); k=media_kind(p)
  try:
   if k=='folder': navigate(p); return
   if k=='archive': extract_selected([p]); return
   if not os.path.isfile(p): raise ValueError('Not a regular file')
   if k=='script' and mode is None: script_choice={'path':p,'choice':1}; return
   if k=='text' and mode is None: file_choice={'path':p,'choice':1}; return
   if k=='script': k='text'
   if k=='image':
    image_started=time.monotonic()
    if image_lib is None:
     image_lib=c.CDLL('libSDL2_image-2.0.so.0')
     bind(image_lib,'IMG_Init',I,I)(1|2|4|8)
    load=bind(image_lib,'IMG_LoadTexture',P,P,c.c_char_p)
    dims=image_dimensions(p); probe_source='header'
    if dims is None:
     probe_source='ffprobe'
     info=subprocess.run(['ffprobe','-v','error','-select_streams','v:0','-show_entries','stream=width,height','-of','json',p],capture_output=True,timeout=8)
     streams=json.loads(info.stdout or b'{}').get('streams',[])
     dims=(streams[0].get('width',0),streams[0].get('height',0)) if streams else (0,0)
    probe_done=time.monotonic()
    if min(dims)<=0 or dims[0]*dims[1]>16000000: raise ValueError('Unsupported or oversized image')
    tx=None; animation=None
    if os.path.splitext(p)[1].lower()=='.gif': tx,animation=load_gif_animation(p,dims)
    if not tx: tx=load(r,os.fsencode(p))
    native_done=time.monotonic()
    fallback=not bool(tx)
    if not tx:
     result=subprocess.run(['ffmpeg','-nostdin','-v','error','-i',p,'-frames:v','1','-vf','scale=1024:768:force_original_aspect_ratio=decrease','-f','image2pipe','-vcodec','bmp','pipe:1'],capture_output=True,timeout=15)
     if result.returncode or not result.stdout: raise ValueError('Unable to decode image')
     buf=c.create_string_buffer(result.stdout); rw=bind(s,'SDL_RWFromConstMem',P,P,I)(buf,len(result.stdout)); sf=bind(s,'SDL_LoadBMP_RW',P,P,I)(rw,1)
     if not sf: raise ValueError('Unable to decode image')
     tx=texture(r,sf); free(sf)
    if not tx: raise ValueError('Unable to open image')
    a=I(); b=I(); query(tx,None,None,c.byref(a),c.byref(b)); viewer=dict(kind=k,path=p,texture=tx,w=a.value,h=b.value,zoom=1.,zoom_step=0,x=0,y=0,original_dims=tuple(dims),size=os.path.getsize(p))
    if animation: viewer.update(animation)
    print('Image startup_ms:',round((time.monotonic()-image_started)*1000), 'probe_ms:',round((probe_done-image_started)*1000),'native_decode_upload_ms:',round((native_done-probe_done)*1000),'probe_source:',probe_source,'fallback:',fallback,'dimensions:',a.value,b.value,flush=True)
   elif k=='text' and mode=='view':
    f=open(p,'rb'); sample=f.read(4096); f.seek(0)
    if b'\x00' in sample: f.close(); raise ValueError('Not a text file')
    viewer=dict(kind='text_view',path=os.path.realpath(p),stream=f,offsets=[0],row=0,top=0,left=0,enc='UTF-8')
   elif k=='text':
    with open(p,'rb') as f:
     st=os.fstat(f.fileno())
     if st.st_size>EDITOR_LIMIT: raise ValueError(EDITOR_LIMIT_MESSAGE)
     raw=f.read(EDITOR_LIMIT+1)
    if len(raw)>EDITOR_LIMIT: raise ValueError(EDITOR_LIMIT_MESSAGE)
    bom=next((q for q in (b'\xef\xbb\xbf',b'\xff\xfe',b'\xfe\xff') if raw.startswith(q)),b'')
    enc={b'\xff\xfe':'utf-16-le',b'\xfe\xff':'utf-16-be'}.get(bom,'utf-8')
    data=raw[len(bom):].decode(enc)
    if '\x00' in data: raise ValueError('Not a text file')
    viewer=dict(kind=k,path=os.path.realpath(p),data=data,original=data,pos=0,top=0,left=0,bom=bom,enc=enc,st=st,newline='\r\n' if '\r\n' in data else '\n',line_starts=None,line_data=None)
   elif k=='video':
    video_choice={'path':p,'choice':1,'column':1}
   elif k=='audio':
    audio_started=time.monotonic()
    mix=c.CDLL('libSDL2_mixer-2.0.so.0')
    ext=os.path.splitext(p)[1].lower()
    flags={'.flac':1,'.mod':2,'.xm':2,'.s3m':2,'.it':2,'.mp3':8,'.ogg':16,'.oga':16,'.mid':32,'.midi':32,'.opus':64}.get(ext,0)
    bind(mix,'Mix_Init',I,I)(flags)
    bind(s,'SDL_InitSubSystem',I,c.c_uint32)(0x10)
    if bind(mix,'Mix_OpenAudio',I,I,c.c_uint16,I,I)(44100,0x8010,2,1024): mix.Mix_Quit(); raise ValueError('Unable to open audio device')
    load=bind(mix,'Mix_LoadMUS',P,c.c_char_p); music=load(os.fsencode(p))
    if not music: mix.Mix_CloseAudio(); mix.Mix_Quit(); raise ValueError('Unsupported audio format')
    bind(mix,'Mix_FreeMusic',None,P); play=bind(mix,'Mix_PlayMusic',I,P,I)
    viewer=dict(kind=k,path=p,mix=mix,music=music,paused=False,volume=128,start=time.monotonic(),position=0.,duration=0.,artist='Unknown',control=2,shuffle=False,repeat=0,history=[p],history_index=0,finished=False)
    mix.Mix_VolumeMusic(128)
    for fraction in range(8): progress_geometry(14+fraction/8,20)
    # Warm all player icon states before starting the audio stream.
    for kind in ('music_shuffle','music_previous','music_play','music_pause','music_next','music_repeat'):
     for col in ((48,48,48),(191,191,191))+(((128,128,128),) if kind in ('music_shuffle','music_repeat') else ()):
      smooth_icon(kind,0,0,50,col,preload=True)
    if play(music,0): raise ValueError('Unable to play audio')
    viewer['start']=time.monotonic()
    print('Audio startup_ms: %.1f'%((viewer['start']-audio_started)*1000),flush=True)
    try: viewer['duration']=max(0.,bind(mix,'Mix_MusicDuration',c.c_double,P)(music))
    except AttributeError: pass
    try:
     raw=bind(mix,'Mix_GetMusicArtistTag',c.c_char_p,P)(music)
     if raw: viewer['artist']=' '.join(raw.decode('utf-8','replace').split()) or 'Unknown'
    except AttributeError: pass
    if viewer['artist']=='Unknown':
     def probe_artist(v,path):
      try:
       meta=subprocess.run(['ffprobe','-v','error','-show_entries','format_tags=artist:stream_tags=artist','-of','json',path],capture_output=True,timeout=5)
       info=json.loads(meta.stdout or b'{}')
       for entry in [info.get('format',{})]+info.get('streams',[]):
        artist=next((str(value).strip() for key,value in entry.get('tags',{}).items() if key.casefold()=='artist' and str(value).strip()),'')
        if artist: v['artist']=' '.join(artist.split()); break
      except (OSError,ValueError,subprocess.SubprocessError): pass
     threading.Thread(target=probe_artist,args=(viewer,p),daemon=True).start()
   else: ask('UNKNOWN FILE TYPE',lambda:None)
  except Exception as e:
   close_view(); print(repr(e),flush=True); ask(operation_error(e),lambda:None)
 # Round 5: renderer and texture upload diagnostics.
 VIDEO_PROFILE_KEYS=('performance','quality')
 VIDEO_PROFILE_LABELS=('PERFORMANCE','QUALITY','CANCEL')
 def video_profile_move(i,column,k):
  cancel=len(VIDEO_PROFILE_KEYS)
  if i==cancel:
   if k=='up': i=min(cancel-1,2*((cancel-1)//2)+column)
  elif k=='left' and i%2: i-=1
  elif k=='right' and not i%2 and i+1<cancel: i+=1
  elif k=='up' and i>=2: i-=2
  elif k=='down':
   column=i%2; i=min(cancel-1,i+2) if i//2<(cancel-1)//2 else cancel
  if i<cancel: column=i%2
  return i,column
 def video_profile_env(profile):
  return {'SDL_RENDER_SCALE_QUALITY':'nearest'} if profile=='performance' else {}
 def video_command(p,profile='quality'):
  if profile not in VIDEO_PROFILE_KEYS: raise ValueError('Unknown playback profile')
  cmd=['ffplay','-hide_banner','-loglevel','warning','-stats','-autoexit','-fs','-seek_interval','10',
       '-analyzeduration','1000000','-probesize','1000000','-sn','-noinfbuf','-framedrop','-filter_threads','1','-threads:a','1','-vst','v:0',
       '-threads:v','8' if profile=='performance' else '4','-fast','-skip_loop_filter:v','all','-sync','audio']
  if profile=='performance': cmd+=['-skip_frame:v','bidir','-sws_flags','neighbor']
  return cmd+['-i',os.path.abspath(p)]
 def video_read_stats(proc,state):
  # Drain FFplay status for the watchdog only; no benchmark logging.
  previous=None
  try:
   import io
   with io.TextIOWrapper(proc.stderr,encoding='utf-8',errors='replace',newline=None) as stream:
    for line in stream:
     if 'fd=' in line and 'vq=' in line:
      now=time.monotonic(); state['heartbeat']=now
      m=re.match(r'^\s*(-?\d+(?:\.\d+)?)\s',line)
      if m:
       clock=float(m.group(1))
       if previous is None or abs(clock-previous)>=.05: previous=clock; state['progress']=now
  except (OSError,ValueError): pass
 def run_video(p,profile='quality'):
  global w,r,joys,start,dirty
  import signal, fcntl, struct
  clear_renderer_caches()
  for j in joys: bind(s,'SDL_JoystickClose',None,P)(j)
  joys=[]
  bind(s,'SDL_DestroyRenderer',None,P)(r); bind(s,'SDL_DestroyWindow',None,P)(w); r=w=None
  bind(s,'SDL_QuitSubSystem',None,c.c_uint32)(0x20|0x200|0x4000)
  error=None; proc=None; reader=None; control=None; paused=False; stopped_by_user=False; mapper=None; mapping=None; keyfd=None; padfd=None
  try:
   env=os.environ.copy(); env['SDL_VIDEODRIVER']='KMSDRM'; env.setdefault('SDL_AUDIODRIVER','alsa')
   profile_env=video_profile_env(profile); env.update(profile_env)
   cmd=video_command(p,profile)
   # Find the physical gamepad by name, without grabbing its events.
   for device in glob.glob('/dev/input/event*'):
    try:
     name=Path('/sys/class/input/'+os.path.basename(device)+'/device/name').read_text().strip()
     if name=='GO-Super Gamepad':
      padfd=os.open(device,os.O_RDONLY|os.O_NONBLOCK); break
    except OSError: pass
   # Create a temporary virtual keyboard before SDL opens its input devices.
   try:
    for device in (('/dev/uinput','/dev/input/uinput') if padfd is not None else ()):
     try: keyfd=os.open(device,os.O_WRONLY|os.O_NONBLOCK); break
     except OSError: pass
    if keyfd is not None:
     fcntl.ioctl(keyfd,0x40045564,1) # UI_SET_EVBIT: EV_KEY
     for key in (105,106): fcntl.ioctl(keyfd,0x40045565,key)
     os.write(keyfd,struct.pack('80sHHHHI256i',b'File Manager video keys',3,1,1,1,0,*([0]*256)))
     fcntl.ioctl(keyfd,0x5501) # UI_DEV_CREATE
     time.sleep(.25)
   except OSError as exc:
    print('VIDEO virtual keyboard:',repr(exc),flush=True)
    if keyfd is not None: os.close(keyfd); keyfd=None
   proc=subprocess.Popen(cmd,cwd=os.path.dirname(os.path.abspath(p)),stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.PIPE,env=env)
   if keyfd is None:
    # Fallback: original single-step mapper, with explicit unused buttons.
    try:
     gptk='/opt/inttools/gptokeyb'
     if os.access(gptk,os.X_OK):
      with tempfile.NamedTemporaryFile(mode='w',suffix='.gptk',dir='/tmp',delete=False) as f:
       mapping=f.name
       f.write('left = left\nright = right\n')
       for button in ('back','start','a','b','x','y','l1','l2','l3','r1','r2','r3','up','down','left_analog_up','left_analog_down','left_analog_left','left_analog_right','right_analog_up','right_analog_down','right_analog_left','right_analog_right'):
        f.write(button+' = "\n')
      mapper=subprocess.Popen([gptk,'-1','ffplay','-c',mapping],stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,env=env)
    except OSError as exc: print('VIDEO hotkeys:',repr(exc),flush=True)
   now=time.monotonic(); state={'heartbeat':now,'progress':now}
   reader=threading.Thread(target=video_read_stats,args=(proc,state),daemon=True); reader.start()
   released_b=False; released_a=False
   if bind(s,'SDL_InitSubSystem',I,c.c_uint32)(0x200)==0:
    control=joystick(0) if s.SDL_NumJoysticks()>0 else None
   get_button=bind(s,'SDL_JoystickGetButton',U,P,I); update_joy=bind(s,'SDL_JoystickUpdate',None)
   held=0; next_seek=0.; pressed=set(); eventfmt=struct.Struct('@llHHi')
   while proc.poll() is None:
    now=time.monotonic()
    if control:
     update_joy(); back=bool(get_button(control,0)); accept=bool(get_button(control,1))
     if not back: released_b=True
     elif released_b:
      stopped_by_user=True; break
     if not accept: released_a=True
     elif released_a:
      released_a=False
      try:
       os.kill(proc.pid,signal.SIGCONT if paused else signal.SIGSTOP); paused=not paused
       state['heartbeat']=state['progress']=now
      except ProcessLookupError: pass
    if keyfd is not None and padfd is not None:
     while True:
      try: data=os.read(padfd,eventfmt.size*32)
      except BlockingIOError: break
      if not data: break
      for _,_,typ,code,value in eventfmt.iter_unpack(data):
       if typ==1 and code in (546,547):
        if value==1: pressed.add(code)
        elif value==0: pressed.discard(code)
     direction=(-1 if 546 in pressed else 1) if len(pressed)==1 and not paused else 0
     first_seek=direction!=held
     if first_seek: held=direction; next_seek=now
     if held and now>=next_seek:
      key=105 if held<0 else 106
      try:
       for typ,code,value in ((1,key,1),(0,0,0),(1,key,0),(0,0,0)):
        os.write(keyfd,eventfmt.pack(0,0,typ,code,value))
      except OSError as exc: print('VIDEO seek input:',repr(exc),flush=True)
      next_seek=now+(.50 if first_seek else .25)
    if not paused and (now-state['heartbeat']>15 or now-state['progress']>15):
     error='Video stalled (watchdog)'; break
    time.sleep(.04)
  except Exception as e: error=operation_error(e)
  finally:
   if proc is not None and proc.poll() is None:
    try:
     if paused: os.kill(proc.pid,signal.SIGCONT)
     proc.terminate()
    except ProcessLookupError: pass
   if padfd is not None: os.close(padfd)
   if keyfd is not None:
    try: fcntl.ioctl(keyfd,0x5502)
    except OSError: pass
    os.close(keyfd)
   if mapper is not None and mapper.poll() is None:
    mapper.terminate()
    try: mapper.wait(timeout=.2)
    except subprocess.TimeoutExpired:
     mapper.kill()
     try: mapper.wait(timeout=.2)
     except subprocess.TimeoutExpired: print('VIDEO mapper did not exit',flush=True)
   if mapping:
    try: os.unlink(mapping)
    except OSError: pass
   if proc is not None:
    if proc.poll() is None:
     try: proc.wait(timeout=.3)
     except subprocess.TimeoutExpired:
      proc.kill()
      try: proc.wait(timeout=2)
      except subprocess.TimeoutExpired:
       # Do not open another KMSDRM renderer while the child still owns it.
       print('VIDEO process did not exit after SIGKILL; kernel/driver may be blocked',flush=True)
    if reader: reader.join(timeout=.1)
    if proc.poll() is None: raise SystemExit('Video process unresponsive; cannot safely restore SDL')
    if proc.returncode and not stopped_by_user and error is None: error='Video player exited with code '+str(proc.returncode)
   if control: bind(s,'SDL_JoystickClose',None,P)(control)
   bind(s,'SDL_QuitSubSystem',None,c.c_uint32)(0x200)
   if bind(s,'SDL_InitSubSystem',I,c.c_uint32)(0x20|0x200|0x4000): raise RuntimeError(err())
   w=window(b'File Manager',0,0,1024,768,0x1001)
   if not w: raise RuntimeError(err())
   r=renderer(w,-1,6) or renderer(w,-1,2) or renderer(w,-1,0)
   if not r: raise RuntimeError(err())
   logical(r,1024,768)
   for i in range(s.SDL_NumJoysticks()):
    j=joystick(i)
    if j: joys.append(j)
   start=time.monotonic(); bind(s,'SDL_PumpEvents',None)(); bind(s,'SDL_RaiseWindow',None,P)(w)
   dirty=True; draw(); dirty=False; bind(s,'SDL_PumpEvents',None)()
  if error: ask(error,lambda:None)
 def adjacent(v,d):
  if search is not None and search.get('ready'):
   items=[p for p,isdir in search['results'] if not isdir and media_kind(p)==v['kind'] and os.path.isfile(p)]
  else:
   folder=os.path.dirname(v['path']); items=sorted((os.path.join(folder,n) for n in os.listdir(folder)),key=str.casefold)
   items=[p for p in items if media_kind(p)==v['kind'] and os.path.isfile(p)]
  if v['path'] in items and len(items)>1:
   n=items.index(v['path'])+d
   if v['kind']=='image':
    if 0<=n<len(items): open_view(items[n])
   else: open_view(items[n%len(items)])
 def save_editor():
  v=viewer; tmp=None
  try:
   payload=v['bom']+v['data'].encode(v['enc'])
   if len(payload)>EDITOR_LIMIT: raise ValueError(EDITOR_LIMIT_MESSAGE)
   st=os.stat(v['path']); old=v['st']
   if (st.st_dev,st.st_ino,st.st_mtime_ns,st.st_size)!=(old.st_dev,old.st_ino,old.st_mtime_ns,old.st_size): raise OSError('File changed outside editor')
   fd,tmp=tempfile.mkstemp(prefix='.file-manager-',dir=os.path.dirname(v['path']))
   with os.fdopen(fd,'wb') as f:
    f.write(payload); os.fchown(f.fileno(),old.st_uid,old.st_gid); os.fchmod(f.fileno(),stat.S_IMODE(old.st_mode)); f.flush(); os.fsync(f.fileno())
   os.replace(tmp,v['path']); tmp=None; close_view(); set_notice('')
  except Exception as e: ask(operation_error(e),lambda:None)
  finally:
   if tmp is not None: os.unlink(tmp)
 def editor_index(v,data):
  # Rebuild the index only after the document changes, not on every key or frame.
  if v.get('line_data') is not data:
   starts=[0]; at=0
   while True:
    at=data.find('\n',at)
    if at<0: break
    starts.append(at+1); at+=1
   v['line_starts']=starts; v['line_data']=data
  return v['line_starts']
 def editor_move(v,k):
  data=v['data']; pos=v['pos']
  if k in ('left','right','colback','colforward'):
   v['pos']=max(0,min(len(data),pos+{'left':-1,'right':1,'colback':-10,'colforward':10}[k]))
  else:
   starts=editor_index(v,data); row=bisect.bisect_right(starts,pos)-1; col=pos-starts[row]
   row=max(0,min(len(starts)-1,row+{'up':-1,'down':1,'pageup':-10,'pagedown':10}[k]))
   end=data.find('\n',starts[row]); end=len(data) if end<0 else end
   if end>starts[row] and data[end-1]=='\r': end-=1
   v['pos']=starts[row]+min(col,end-starts[row])
  if 0<v['pos']<len(data) and data[v['pos']-1:v['pos']+1]=='\r\n': v['pos']+=1 if k in ('right','colforward') else -1
 def stream_line(v,n,display_left=0,display_width=2048):
  f=v['stream']; offsets=v['offsets']
  while len(offsets)<=n:
   f.seek(offsets[-1]); chunk=f.readline(16384)
   if not chunk: return None
   while chunk and not chunk.endswith(b'\n'): chunk=f.readline(16384)
   offsets.append(f.tell())
  f.seek(offsets[n]); raw=f.readline(16384)
  if not raw: return None
  # Incremental UTF-8 decode maintains code points across read boundaries;
  # expand tabs from the start of the logical line before horizontal slicing.
  import codecs
  decoder=codecs.getincrementaldecoder('utf-8')('replace'); column=0; pieces=[]; kept=0
  while raw and kept<display_width:
   end=raw.endswith(b'\n') or len(raw)<16384
   decoded=decoder.decode(raw,final=end)
   if end: decoded=decoded.rstrip('\r\n')
   expanded=(' '* (column%4)+decoded).expandtabs(4)[column%4:]
   begin=max(0,display_left-column)
   if begin<len(expanded):
    piece=expanded[begin:begin+display_width-kept]; pieces.append(piece); kept+=len(piece)
   column+=len(expanded)
   if end: break
   raw=f.readline(16384)
  return ''.join(pieces)
 def view_action(k):
  global save_choice
  v=viewer
  if k=='back' and v['kind']=='image' and v['zoom_step']:
   v['zoom_step']-=1; v['zoom']=1+v['zoom_step']*.25
   if not v['zoom_step']: v['x']=v['y']=0
   return
  if k in ('back','exit'):
   if v['kind']=='audio': set_notice('')
   if v['kind']=='text' and v['data']!=v['original']: save_choice=1
   else: close_view()
   return
  if v['kind']=='text_view':
   if k in ('up','down','pageup','pagedown'):
    target=max(0,v['top']+{'up':-1,'down':1,'pageup':-document_rows(),'pagedown':document_rows()}[k])
    if stream_line(v,target) is None:
     target=min(target,max(0,len(v['offsets'])-2))
    v['top']=target; v['row']=target
   elif k=='left': v['left']=max(0,v['left']-8)
   elif k=='right': v['left']+=8
   elif k=='colback': v['left']=max(0,v['left']-10)
   elif k=='colforward': v['left']+=10
   return
  if v['kind'] in ('image','audio') and k in ('pageup','pagedown'): return
  if v['kind']=='image':
   if k=='open':
    v['zoom_step']=min(4,v['zoom_step']+1); v['zoom']=1+v['zoom_step']*.25
    if not v['zoom_step']: v['x']=v['y']=0
   elif k=='left':
    if v['zoom_step']==0: adjacent(v,-1)
    else: v['x']+=64
   elif k=='right':
    if v['zoom_step']==0: adjacent(v,1)
    else: v['x']-=64
   elif k=='up': v['y']+=64
   elif k=='down': v['y']-=64
  elif v['kind']=='text':
   if k in ('up','down','left','right','pageup','pagedown','colback','colforward'): editor_move(v,k)
   elif k=='open':
    def commit(data):
     try:
      if len(v['bom'])+len(data.encode(v['enc']))>EDITOR_LIMIT: return EDITOR_LIMIT_MESSAGE
     except UnicodeError: return 'UNABLE TO ENCODE TEXT'
     v['data']=data; v['line_data']=None; return None
    open_keyboard('EDITOR',v['data'],commit); keyboard['cursor']=v['pos']; keyboard['row']=0
  elif v['kind']=='audio':
   if k in ('left','right'): v['control']=max(0,min(4,v['control']+(-1 if k=='left' else 1)))
   elif k=='open': audio_control(v)
 def audio_items(v):
  if search is not None and search.get('ready'):
   items=[p for p,isdir in search['results'] if not isdir]
  else:
   folder=os.path.dirname(v['path']); items=sorted((os.path.join(folder,n) for n in os.listdir(folder)),key=str.casefold)
  return list(dict.fromkeys(p for p in items if media_kind(p)=='audio' and os.path.isfile(p)))
 def audio_change(v,d,automatic=False):
  global dirty
  try: items=audio_items(v)
  except OSError: return False
  current=v['path']; target=None
  history=v['history'][:]; index=v['history_index']
  if automatic and v['repeat']==1: target=current
  elif v['shuffle']:
   if d<0:
    if index>0: index-=1; target=history[index]
   elif index+1<len(history): index+=1; target=history[index]
   else:
    choices=[p for p in items if p not in history]
    if not choices and (not automatic or v['repeat']==2):
     history=[current]; index=0; choices=[p for p in items if p!=current] or items
    if choices: target=random.choice(choices); history.append(target); index+=1
  elif current in items:
   n=items.index(current)+d
   if 0<=n<len(items): target=items[n]
   elif items and (not automatic or v['repeat']==2): target=items[n%len(items)]
  if target is None: return False
  if target==current:
   if v['mix'].Mix_PlayMusic(v['music'],0)==0:
    v.update(finished=False,paused=False,position=0.,start=time.monotonic()); dirty=True; return True
   return False
  open_view(target)
  if viewer is not None and viewer['kind']=='audio':
   viewer.update(control=v['control'],shuffle=v['shuffle'],repeat=v['repeat'],history=history,history_index=index)
  dirty=True
  return True
 def audio_control(v):
  n=v['control']; m=v['mix']
  if n==0:
   v['shuffle']=not v['shuffle']; v['history']=[v['path']]; v['history_index']=0
   set_notice('Shuffle enabled' if v['shuffle'] else 'Shuffle disabled')
  elif n in (1,3): audio_change(v,-1 if n==1 else 1)
  elif n==2:
   if v['finished']:
    if m.Mix_PlayMusic(v['music'],0)==0: v.update(finished=False,paused=False,position=0.,start=time.monotonic())
   elif v['paused']: m.Mix_ResumeMusic(); v['start']=time.monotonic()-v['position']; v['paused']=False
   else: v['position']=audio_position(v); m.Mix_PauseMusic(); v['paused']=True
  else:
   v['repeat']=(v['repeat']+1)%3
   set_notice(('Repeat disabled','Repeat one enabled','Repeat all enabled')[v['repeat']])
 def audio_seek(v,d):
  global dirty
  if v['finished']: return
  pos=max(0,audio_position(v)+d*10)
  if v['duration']: pos=min(pos,max(0,v['duration']-.05))
  try:
   if bind(v['mix'],'Mix_SetMusicPosition',I,c.c_double)(pos)==0:
    v['position']=pos; v['start']=time.monotonic()-pos; dirty=True
  except AttributeError: pass
 def audio_position(v):
  if v['finished']: return v['duration'] or v['position']
  try:
   pos=bind(v['mix'],'Mix_GetMusicPosition',c.c_double,P)(v['music'])
   if pos>=0: return pos
  except AttributeError: pass
  return v['position'] if v['paused'] else max(0,time.monotonic()-v['start'])
 def audio_display_position(v):
  if v['finished']: return v['duration'] or v['position']
  if v['paused']: return v['position']
  return max(0.,time.monotonic()-v['start'])
 def audio_frame_key(v):
  dur=v['duration']; pos=audio_display_position(v); pos=min(pos,dur) if dur else pos
  return (int(pos),round(824*pos/dur*8) if dur else 0,v.get('artist','Unknown'),v['control'],v['paused'],v['finished'],v['shuffle'],v['repeat'])
 DOCUMENT_PITCH=32
 def document_rows(): return max(1,(editor_footer-20-CONTENT_TOP)//DOCUMENT_PITCH)
 def document_top(): return CONTENT_TOP+max(0,editor_footer-20-CONTENT_TOP-document_rows()*DOCUMENT_PITCH)//2
 def middle_filename(name,size,width,changed=False):
  return middle_text(name+(' *' if changed else ''),size,width)
 def draw_document(v):
  editor=v['kind']=='text'; opened=editor and keyboard is not None
  face=('mono',25); header=HEADER_FONT; side=HEADER_SIDE
  footer=editor_footer; count=document_rows(); body_top=document_top(); muted=(128,128,128)
  if editor:
   data=keyboard['value'] if opened else v['data']; pos=keyboard['cursor'] if opened else v['pos']
   starts=editor_index(v,data); row=bisect.bisect_right(starts,pos)-1; col=pos-starts[row]
   v['top']=max(0,min(row,max(v['top'],row-count+1)))
   last=len(starts); changed=data!=v['original']; right=v['enc'].upper(); left='Ln %d | Col %d'%(row+1,col+1)
  else:
   # Discover only the visible range; the viewer remains streaming.
   last=max(1,v['top']+count); changed=False; right=v['enc'].upper(); left='Read-only'
  half=max(0, min(512-20-measured_width(left,side)-20,512-20-measured_width(right,side)-20))
  label=middle_filename(os.path.basename(v['path']),header,half*2,changed)
  header_text(left,20,HEADER_LINE//2,side); header_text(label,512,HEADER_LINE//2,header,align='center'); header_text(right,1004,HEADER_LINE//2,side,align='right')
  box(20,HEADER_LINE,984,1,0,track)
  number_width=measured_width(str(last),20); nx=20+number_width; tx=nx+20; width=1004-tx
  if editor:
   # Tabs are expanded from the real start of each line, not from the scroll offset.
   # Use display columns for horizontal scrolling, and logical columns for status.
   prefix=data[starts[row]:pos].rstrip('\r').expandtabs(4); cursor_col=len(prefix)
   v['left']=cursor_window(prefix,cursor_col,v['left'],face,width-2)
  for i in range(count):
   n=v['top']+i
   if editor:
    if n>=len(starts): break
    end=data.find('\n',starts[n]); end=len(data) if end<0 else end
    q=data[starts[n]:end].rstrip('\r')
   else:
    q=stream_line(v,n,v['left'],width*2+32)
    if q is None: break
   yy=body_top+i*DOCUMENT_PITCH+DOCUMENT_PITCH//2; text(str(n+1),nx,yy,20,muted,'right')
   if editor: q=q.expandtabs(4)[v['left']:v['left']+width*2+32]
   shown=visible_prefix(q,face,width)
   text(shown,tx,yy,face)
  if editor:
   xx=tx+measured_width(prefix[v['left']:],face); yy=body_top+(row-v['top'])*DOCUMENT_PITCH+DOCUMENT_PITCH//2
   if cursor_visible and tx<=xx<1004:
    hh=min(30,bind(t,'TTF_FontHeight',I,P)(fonts[face])); box(xx,yy-hh//2,2,hh,0,tint(white,(0,0,0)))
 def draw_view():
  v=viewer; k=v['kind']
  if k=='image':
   left='%d × %d px'%v['original_dims']; right=amount(v['size']); side=HEADER_SIDE
   half=max(0,min(492-measured_width(left,side)-20,492-measured_width(right,side)-20))
   label=middle_filename(os.path.basename(v['path']),HEADER_FONT,half*2,False)
   header_text(left,20,HEADER_LINE//2,side); header_text(label,512,HEADER_LINE//2,HEADER_FONT,align='center'); header_text(right,1004,HEADER_LINE//2,side,align='right')
   box(20,HEADER_LINE,984,1,0,track)
   aw=984; ah=748-CONTENT_TOP
   scale=min(aw/v['w'],ah/v['h'])*v['zoom']; a=max(1,int(v['w']*scale)); b=max(1,int(v['h']*scale))
   mx=max(0,a-aw)//2; my=max(0,b-ah)//2
   x=max(-mx,min(mx,v['x'])); y=max(-my,min(my,v['y'])); v['x'],v['y']=x,y
   clip=bind(s,'SDL_RenderSetClipRect',I,P,c.POINTER(Rect))
   clip(r,c.byref(Rect(20,CONTENT_TOP,aw,ah)))
   try: copy(r,v['texture'],None,c.byref(Rect(20+(aw-a)//2+x,CONTENT_TOP+(ah-b)//2+y,a,b)))
   finally: clip(r,None)
  elif k in ('text_view','text'):
   draw_document(v)
  else:
   pos=audio_display_position(v); dur=v['duration']; pos=min(pos,dur) if dur else pos
   v['last_audio_frame']=audio_frame_key(v)
   def clock(n): return '%d:%02d'%(int(n)//60,int(n)%60)
   elapsed=clock(pos); total=clock(dur) if dur else '--:--'
   title=fit(os.path.splitext(os.path.basename(v['path']))[0],50,960)
   artist=fit(v.get('artist','Unknown'),25,960)
   def visible_height(msg,size):
    lo,hi=glyph_bounds(msg,size);return max(1,hi-lo)
   # Fixed reference metrics keep the time row stationary as digits change.
   time_h=visible_height('00:00',25);button_y=641
   time_top=button_y-40-time_h;bar_y=time_top-20-20
   artist_h=visible_height(artist,25);artist_top=bar_y-30-artist_h
   title_h=visible_height(title,50);title_top=artist_top-20-title_h
   # Original two-note outline, precomputed with 4x4 supersampling.
   icon_size=240;icon_y=round((title_top-icon_size)/2)
   copy(r,music_note_texture(),None,c.byref(Rect(392,icon_y,240,240)))
   text(title,512,glyph_center_y(title,50,title_top+title_h/2),50,align='center')
   text(artist,512,glyph_center_y(artist,25,artist_top+artist_h/2),25,align='center')
   audio_progress_shape(100,bar_y,824,20,track)
   if dur:audio_progress_shape(100,bar_y,max(0,min(824,824*pos/dur)),20,white,191)
   ty=glyph_center_y('00:00',25,time_top+time_h/2)
   text(elapsed,100,ty,25);text(total,924,ty,25,align='right')
   for i,cx in enumerate((202,357,512,667,822)):
    selected_control=i==v['control']; cy=button_y+40
    if selected_control: box(cx-40,button_y,80,80,10,selection)
    enabled=i not in (0,4) or (v['shuffle'] if i==0 else v['repeat'])
    col=(48,48,48) if selected_control else (191,191,191) if enabled else (128,128,128)
    kind=('music_shuffle','music_previous','music_play' if v['paused'] or v['finished'] else 'music_pause','music_next','music_repeat')[i]
    smooth_icon(kind,cx,cy,50,col)
    if i==4 and v['repeat']: optical('1' if v['repeat']==1 else 'A',cx,cy,20,(0,0,0) if selected_control else white,'center')
 @lru_cache(maxsize=1)
 def music_note_texture():
  # Precomputed 4x4 antialiased original note; no runtime rasterization.
  import base64,zlib
  data=zlib.decompress(base64.b64decode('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'))
  pixels=(U*len(data)).from_buffer_copy(data)
  sf=bind(s,'SDL_CreateRGBSurfaceFrom',P,P,I,I,I,I,c.c_uint32,c.c_uint32,c.c_uint32,c.c_uint32)(c.cast(pixels,P),240,240,32,960,0xff,0xff00,0xff0000,0xff000000)
  if not sf:raise RuntimeError(err())
  tx=texture(r,sf);free(sf)
  if not tx:raise RuntimeError(err())
  bind(s,'SDL_SetTextureBlendMode',I,P,I)(tx,1)
  return tx
 def draw_option_choice(d):
  dim(); draw_popup('EDIT OR VIEW ITEM?',('EDIT','VIEW','CANCEL'),d['choice'])
 def draw_script_choice(): draw_option_choice(script_choice)
 # Immutable 2x2 AA coverage masks, generated offline from the original rasterizer.
 smooth_cache={}
 @lru_cache(maxsize=1)
 def embedded_icon_masks():
  import base64,zlib
  data=json.loads(zlib.decompress(base64.b64decode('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')))
  return {key:(dim,base64.b64decode(mask)) for key,(dim,mask) in data.items()}
 def raster_icon_fallback(kind,size,col,active=False):
  paths=[]; fills=[]
  if kind.startswith('music_'):
   extent=float(size); scale=size/50.; center=(0.,0.)
   if kind=='music_shuffle':
    paths=[([(-21,-14),(-15,-14),(-7,-10),(7,10),(15,14),(21,14)],4), ([(12,5),(21,14),(12,23)],4),([(-21,14),(-15,14),(-7,10),(7,-10),(15,-14),(21,-14)],4), ([(12,-23),(21,-14),(12,-5)],4)]
   elif kind=='music_repeat':
    paths=[([(-21,-3),(-21,-11),(-17,-16),(-11,-18),(21,-18)],4), ([(12,-25),(21,-18),(12,-10)],4), ([(21,3),(21,11),(17,16),(11,18),(-21,18)],4), ([(-12,10),(-21,18),(-12,25)],4)]
   elif kind=='music_pause': fills=[[(-19,-20),(-5,-20),(-5,20),(-19,20)],[(5,-20),(19,-20),(19,20),(5,20)]]
   elif kind=='music_play': fills=[[(-16,-21),(21,0),(-16,21)]]
   else:
    sign=1 if kind=='music_previous' else -1
    fills=[[(sign*x,y) for x,y in poly] for poly in [[(-24,-20),(-19,-20),(-19,20),(-24,20)],[(-19,0),(2,-18),(2,18)],[(2,0),(24,-18),(24,18)]]]
  elif kind in ('Shift','Backspace','Enter'):
   if kind=='Shift':
    shape=[(0,-14),(14,-1),(6,-1),(6,13),(-6,13),(-6,-1),(-14,-1)]
    paths=[(shape+[shape[0]],3.)]
    if active: fills=[shape]
   elif kind=='Backspace':
    paths=[([(-18,0),(-8,-12),(17,-12),(17,12),(-8,12),(-18,0)],3.),([(-2,-6),(10,6)],3.),([(10,-6),(-2,6)],3.)]
   else:
    paths=[([(15,-12),(15,3),(-15,3)],3.),([(-6,-6),(-15,3),(-6,12)],3.)]
   extent=float(size); scale=size/44.; center=(0.,0.)
  else:
   extent=float(size); scale=size/24.; center=(12.,12.)
   if kind=='folder':
    paths=[([(2,5),(3,3),(8,3),(10,4),(12,6),(20,6),(22,8),(22,18),(20,20),(4,20),(2,18),(2,5)],2.)]
   else:
    paths=[([(14,2),(6,2),(4,4),(4,20),(6,22),(18,22),(20,20),(20,8),(14,2),(14,8),(20,8)],2.)]
    shapes={'archive':[[(12,10),(12,16)],[(10.5,10),(13.5,10)],[(10.5,12),(13.5,12)],[(10.5,14),(13.5,14)],[(10.5,16),(13.5,16),(13.5,20),(10.5,20),(10.5,16)]],
     'script':[[(8,12),(12,15),(8,18)],[(14,18),(17,18)]],
     'image':[[(6.7,18.5),(10.4,14.4),(12.8,17.1),(15.4,14.2),(17.3,18.5)],[(9+1.15*math.cos(i*math.tau/16),11.7+1.15*math.sin(i*math.tau/16)) for i in range(17)]],
     'audio':[[(12.5,17.7),(12.5,10.8),(16.3,12.1),(16.3,13.6),(12.5,12.3)],[(10.3+2.2*math.cos(i*math.tau/20),17.5+1.45*math.sin(i*math.tau/20)) for i in range(21)]],
     'video':[[(8.4,11.2),(16.3,15),(8.4,18.8),(8.4,11.2)]], 'text':[[(8,13),(16,13)],[(8,17),(16,17)]]}
    inner=shapes.get(kind,[])
    if inner:
     xs=[x for pts in inner for x,y in pts]; ys=[y for pts in inner for x,y in pts]
     dx=12-(min(xs)+max(xs))/2; dy=15-(min(ys)+max(ys))/2
     ox,oy={"archive":(0.,-.61),"script":(.44,0.),"video":(1.14,0.)}.get(kind,(0.,0.))
     dx+=ox/scale; dy+=oy/scale
     paths.extend(([(x+dx,y+dy) for x,y in pts],2.) for pts in inner)
  segments=[]
  for points,width in paths:
   radius=(2. if kind not in ('Shift','Backspace','Enter') and not kind.startswith('music_') else width*scale)/2.
   for a,b in zip(points,points[1:]):
    ax=(a[0]-center[0])*scale; ay=(a[1]-center[1])*scale
    bx=(b[0]-center[0])*scale; by=(b[1]-center[1])*scale
    segments.append((ax,ay,bx-ax,by-ay,(bx-ax)**2+(by-ay)**2,radius))
  pad=2; dim=int(math.ceil(extent))+2*pad
  raw=bytearray(dim*dim*4)
  # Rasterize using 2x2 subpixel coverage for antialiasing.
  for iy in range(dim):
   for ix in range(dim):
    hits=0
    for sy in range(2):
     yy=iy-pad-extent/2+(sy+0.5)/2
     for sx in range(2):
      xx=ix-pad-extent/2+(sx+0.5)/2
      inside=False
      for shape in fills:
       poly=[(px*scale,py*scale) for px,py in shape]; j=len(poly)-1; hit=False
       for i in range(len(poly)):
        x1,y1=poly[i]; x2,y2=poly[j]
        if ((y1>yy)!=(y2>yy)) and xx<(x2-x1)*(yy-y1)/(y2-y1)+x1: hit=not hit
        j=i
       if hit: inside=True; break
      if not inside:
       for ax,ay,dx,dy,d2,rad in segments:
        u=max(0.,min(1.,((xx-ax)*dx+(yy-ay)*dy)/d2)) if d2 else 0.
        if (xx-ax-u*dx)**2+(yy-ay-u*dy)**2<=rad*rad:
         inside=True; break
      hits+=inside
    if hits:
     i=(iy*dim+ix)*4; raw[i:i+4]=bytes((*col,round(255*hits/4)))
  return dim,pad,extent,bytes(raw)
 def smooth_icon(kind,cx,cy,size,col,active=False,preload=False):
  key=(kind,size,tuple(col),bool(active))
  item=smooth_cache.get(key)
  if item is None:
   saved=embedded_icon_masks().get(f'{kind}:{size}:{int(bool(active) if kind=="Shift" else False)}')
   if saved is None:
    dim,pad,extent,raw=raster_icon_fallback(kind,size,col,active)
    raw=bytearray(raw)
   else:
    dim,mask=saved;pad=2;extent=float(size)
    raw=bytearray(dim*dim*4);raw[3::4]=mask
    # Transparent RGB stays zero, exactly like the original rasterizer.
    opaque=bytes(bool(a) for a in mask)
    for channel,value in enumerate(col):
     raw[channel::4]=opaque.translate(bytes([0,value])+bytes(254))
   pixels=(c.c_uint8*len(raw)).from_buffer(raw)
   surface_from=bind(s,'SDL_CreateRGBSurfaceFrom',P,P,I,I,I,I,c.c_uint32,c.c_uint32,c.c_uint32,c.c_uint32)
   sf=surface_from(c.cast(pixels,P),dim,dim,32,dim*4,0x000000ff,0x0000ff00,0x00ff0000,0xff000000)
   if not sf: return
   tx=texture(r,sf); free(sf)
   if not tx: return
   bind(s,'SDL_SetTextureBlendMode',I,P,I)(tx,1)
   item=(tx,dim,pad,extent)
   smooth_cache[key]=item
  if preload: return
  tx,dim,pad,extent=item
  # Icon coordinates are unchanged; only the edge coverage is smoothed.
  dst=Rect(round(cx-extent/2-pad),round(cy-extent/2-pad),dim,dim)
  # Match text opacity: light icons use 75% white; dark icons on
  # highlighted rows remain fully opaque, just like dark text.
  alpha_mod(tx,191 if max(col)>100 else 255)
  copy(r,tx,None,c.byref(dst))
 def draw_file_icon(k,x,y,size,col):
  smooth_icon(k,x,y,size,col)
 cursor_epoch=time.monotonic(); cursor_visible=True
 def exit_app():
  raise SystemExit
 def action(k):
  global active,dirty,notice,menu,choice,pending,dialog,script_choice,file_choice,video_choice,save_choice,cursor_epoch,cursor_visible
  cursor_epoch=time.monotonic(); cursor_visible=True
  if k in ('colback','colforward') and (viewer is None or viewer['kind'] not in ('text','text_view') or dialog is not None or save_choice is not None): return
  dirty=True
  if video_choice is not None:
   d=video_choice; i=d['choice']
   if k in ('left','right','up','down'):
    d['choice'],d['column']=video_profile_move(i,d['column'],k)
   elif k in ('back','exit'): video_choice=None
   elif k=='open':
    video_choice=None
    if i<len(VIDEO_PROFILE_KEYS):
     try:
      run_video(d['path'],VIDEO_PROFILE_KEYS[i])
     except Exception as e:
      print('Video playback:',repr(e),flush=True); ask(operation_error(e),lambda:None)
   return
  if script_choice is not None or file_choice is not None:
   d=script_choice if script_choice is not None else file_choice; i=d['choice']
   if k in ('left','right') and i<2: d['choice']=0 if k=='left' else 1
   elif k=='down': d['choice']=2
   elif k=='up' and i==2: d['choice']=1
   elif k in ('back','exit'):
    if script_choice is not None: script_choice=None
    else: file_choice=None
   elif k=='open':
    if script_choice is not None: script_choice=None
    else: file_choice=None
    if i==0: open_view(d['path'],'edit')
    elif i==1: open_view(d['path'],'view')
   return
  if save_choice is not None:
   i=save_choice
   if k in ('left','right') and i<2: save_choice=0 if k=='left' else 1
   elif k=='down': save_choice=2
   elif k=='up' and i==2: save_choice=1
   elif k in ('back','exit'): save_choice=None
   elif k=='open':
    save_choice=None
    if i==0: close_view()
    elif i==1: save_editor()
   return
  if dialog is not None:
   d=dialog
   if k in ('left','right') and d['cancel'] is not None: d['choice']=0 if k=='left' else 1
   elif k in ('open','back','exit'):
    dialog=None
    fn=d['callback'] if k=='open' and (d['cancel'] is None or d['choice']==1) else d['cancel']
    if fn: fn()
   return
  if keyboard is not None: keyboard_action(k); return
  if viewer is not None: view_action(k); return
  if job is not None: job_action(k); return
  if search is not None: search_action(k); return
  if menu:
   labels=menu_labels(); choice=min(choice,len(labels)-1); label=labels[choice]
   if k in ('up','down'): choice=(choice+(-1 if k=='up' else 1))%len(labels)
   elif k in ('back','exit','menu'): menu=''
   elif k=='open':
    if label=='Exit': raise SystemExit
    elif label=='Open':
     menu=''; items=targets()
     if len(items)==1:
      open_view(items[0])
    elif label in ('Move','Copy'):
     if targets(): queue_transfer(label,targets())
     else: set_notice('No items selected')
     menu=''
    elif label=='Select all':
     marked.update((os.path.join(paths[active],e[0]),None) for e in entries[active]); set_notice(''); menu=''
    elif label=='Select none':
     [marked.pop(os.path.join(paths[active],e[0]),None) for e in entries[active]]; set_notice(''); menu=''
    elif label in ('Rename','New folder'): menu=''; begin_name(label=='Rename')
    elif label=='Search': menu=''; begin_search()
    elif label=='Paste': menu=''; paste()
    elif label=='Delete': menu=''; delete_selected()
    elif label=='Compress': menu=''; compress_selected()
    elif label=='Extract': menu=''; extract_selected(targets())
    else: menu=''
   return
  if k=='menu': menu='actions'; choice=0; return
  if k=='exit': raise SystemExit
  if k in ('left','right'):
   active=0 if k=='left' else 1
   return
  if k=='back':
   old=paths[active]; parent=os.path.dirname(old)
   if parent!=old:
    navigate(parent)
    if paths[active]==parent:
     for j,(name,_,__) in enumerate(entries[active]):
      if name==os.path.basename(old):
       selected[active]=j; offsets[active]=max(0,j-VISIBLE_ROWS+1); break
   else: ask('EXIT?',exit_app,lambda:None,default=1)
   return
  if k=='mark':
   if entries[active]:
    target=os.path.join(paths[active],entries[active][selected[active]][0])
    if target in marked: marked.pop(target,None)
    else: marked[target]=None
    selected[active]=min(len(entries[active])-1,selected[active]+1)
    offsets[active]=max(0,min(selected[active],max(offsets[active],selected[active]-VISIBLE_ROWS+1)))
   return
  if k=='open':
   if not entries[active]: return
   name,d,_=entries[active][selected[active]]
   open_view(os.path.join(paths[active],name))
   return
  if k in ('up','down','pageup','pagedown'):
   if entries[active] and k in ('up','down'):
    selected[active]=(selected[active]+(-1 if k=='up' else 1))%len(entries[active])
   else:
    selected[active]=max(0,min(len(entries[active])-1,selected[active]+{'up':-1,'down':1,'pageup':-10,'pagedown':10}[k]))
   offsets[active]=max(0,min(selected[active],max(offsets[active],selected[active]-(VISIBLE_ROWS-1))))
  if k=='refresh': refresh(active)
 measure=bind(t,'TTF_SizeUTF8',I,P,c.c_char_p,c.POINTER(I),c.POINTER(I))
 @lru_cache(maxsize=2048)
 def text_metrics(msg,size):
  a=I(); b=I(); measure(fonts[size],str(msg).encode('utf-8','replace'),c.byref(a),c.byref(b)); return a.value,b.value
 def text_height(msg,size): return text_metrics(msg,size)[1]
 def wrap_message(msg,width,size=26):
  lines=[]
  for paragraph in str(msg).splitlines() or ['']:
   line=''
   for word in paragraph.split():
    candidate=(line+' '+word).strip()
    if text_metrics(candidate,size)[0]<=width: line=candidate; continue
    if line: lines.append(line); line=''
    while word and text_metrics(word,size)[0]>width:
     n=len(word)
     while n>1 and text_metrics(word[:n],size)[0]>width: n-=1
     lines.append(word[:n]); word=word[n:]
    line=word
   if line: lines.append(line)
  return lines or [' ']
 def button_inner(labels):
  widths=[max(320,measured_width(label,(26,'bold'))+80) for label in labels]
  if len(labels)==1: return widths[0]
  paired=widths[:-1] if len(labels)%2 else widths
  return max(2*max(paired)+20,widths[-1] if len(labels)%2 else 0)
 def modal_buttons(labels,choice,y,card_width=740):
  inner=card_width-80; left=(1024-card_width)//2+40
  for i,label in enumerate(labels):
   last=len(labels)>1 and len(labels)%2 and i==len(labels)-1
   width=inner if last or len(labels)==1 else (inner-20)//2 if i%2==0 else inner-20-(inner-20)//2
   x=left if last or len(labels)==1 or i%2==0 else left+(inner-20)//2+20
   if len(labels)==1 and label=='OK': width=320; x=(1024-width)//2
   yy=y+(i//2)*100; sel=i==choice
   box(x,yy,width,80,10,selection if sel else secondary)
   optical(label,x+width//2,yy+40,(26,'bold'),(0,0,0) if sel else white,'center')
 def draw_video_profiles(choice):
  draw_popup('PLAY IN PERFORMANCE OR QUALITY MODE?',VIDEO_PROFILE_LABELS,choice)
 def draw_popup(message,labels,choice,destination=None,description=None):
  msg=str(message)
  if destination is None and len(labels)==1 and description is None:
   reason=msg.removeprefix('Operation failed: ') if hasattr(msg,'removeprefix') else msg[len('Operation failed: '):] if msg.startswith('Operation failed: ') else msg
   reason=reason[:1].upper()+reason[1:].lower() if reason.isupper() else reason[:1].upper()+reason[1:]
   description=reason; msg='OPERATION FAILED'
  if destination is not None: description='Destination: '+str(destination)
  size=28
  rows=[(v,size) for v in wrap_message(msg.upper(),904,size)]
  if description is not None:
   rows.extend((v,25) for v in ( [middle_text(description,25,904)] if destination is not None else wrap_message(description,904,25)))
  buttons_h=((len(labels)+1)//2)*100-20
  bottom_gap=30 if description is not None else 40
  available=728-80-bottom_gap-buttons_h
  kept=[]; block=0
  for v,sz in rows:
   lh=visible_height(v,sz); extra=(30 if description is not None and sz==25 and kept[-1][1]!=25 else 15) if kept else 0
   if block+extra+lh>available: break
   kept.append((v,sz,lh)); block+=extra+lh
  if len(kept)<len(rows) and kept:
   v,sz,lh=kept[-1]; v=fit(v+'…',sz,904); new_h=visible_height(v,sz)
   if block-lh+new_h<=available: kept[-1]=(v,sz,new_h); block+=new_h-lh
  width=80+min(904,max([button_inner(labels)]+[text_metrics(v,sz)[0] for v,sz,lh in kept]))
  h=80+bottom_gap+block+buttons_h; top=(768-h)//2
  box((1024-width)//2,top,width,h,10,card); y=top+40
  for idx,(v,sz,lh) in enumerate(kept):
   if idx: y+=30 if description is not None and sz==25 and kept[idx-1][1]!=25 else 15
   optical(v,512,y+lh/2,sz,align='center'); y+=lh
  modal_buttons(labels,choice,top+40+bottom_gap+block,width)
 @lru_cache(maxsize=1024)
 def fit(msg,size,width):
  def fits(v):
   a=I(); b=I(); return measure(fonts[size],v.encode('utf-8','replace'),c.byref(a),c.byref(b))==0 and a.value<=width
  if fits(msg): return msg
  while msg and not fits(msg+'…'): msg=msg[:-1]
  return msg+'…'
 @lru_cache(maxsize=1024)
 def middle_text(msg,size,width):
  if measured_width(msg,size)<=width: return msg
  ew=measured_width('…',size)
  if ew>width: return ''
  budget=width-ew
  def take(value,limit,reverse=False):
   lo=0; hi=len(value)
   while lo<hi:
    n=(lo+hi+1)//2; part=value[-n:] if reverse else value[:n]
    if measured_width(part,size)<=limit: lo=n
    else: hi=n-1
   return (value[-lo:] if lo else '') if reverse else value[:lo]
  left=take(msg,budget//2); right=take(msg,budget-budget//2,True)
  return left+'…'+right
 def fit_path(msg,size,width): return middle_text(msg,size,width)
 blend=bind(s,'SDL_SetRenderDrawBlendMode',I,P,I)
 fill=bind(s,'SDL_RenderFillRect',I,P,c.POINTER(Rect))
 @lru_cache(maxsize=2048)
 def glyph_bounds(title,size):
  # Center the visible uppercase glyph bounds between card top and field top.
  font=fonts[size]; ascent=bind(t,'TTF_FontAscent',I,P)(font)
  metrics=bind(t,'TTF_GlyphMetrics',I,P,c.c_uint16,*([c.POINTER(I)]*5))
  bounds=[]
  for ch in title:
   if ch.isspace(): continue
   vals=[I() for _ in range(5)]
   if ord(ch)<=65535 and metrics(font,ord(ch),*[c.byref(v) for v in vals])==0:
    bounds.append((vals[2].value,vals[3].value))
  if not bounds: return (0,0)
  low=min(v[0] for v in bounds); high=max(v[1] for v in bounds)
  return ascent-high,ascent-low
 def glyph_center_y(title,size,center):
  lo,hi=glyph_bounds(title,size)
  return round(center+text_metrics(title,size)[1]//2-(lo+hi)/2)
 def visible_height(msg,size):
  lo,hi=glyph_bounds(msg,size); return max(1,hi-lo)
 def optical(msg,x,y,size=18,col=white,align='left',opacity=1):
  text(msg,x,glyph_center_y(msg,size,y),size,col,align,opacity)
 @lru_cache(maxsize=32)
 def font_ascent(size):
  return bind(t,'TTF_FontAscent',I,P)(fonts[size])
 @lru_cache(maxsize=64)
 def reference_baseline(size,reference):
  lo,hi=glyph_bounds(reference,size)
  return font_ascent(size)-(lo+hi)/2
 def baseline_text(msg,x,baseline,size=18,col=white,align='left',opacity=1):
  text(msg,x,round(baseline)-font_ascent(size)+text_metrics(str(msg),size)[1]//2,size,col,align,opacity)
 def stable(msg,x,y,size=18,col=white,align='left',opacity=1,reference_size=None,reference='Ágj'):
  baseline_text(msg,x,y+reference_baseline(size if reference_size is None else reference_size,reference),size,col,align,opacity)
 def header_text(msg,x,y,size=HEADER_FONT,col=white,align='left'):
  baseline_text(msg,x,HEADER_PAD+reference_baseline(HEADER_FONT,'H0123456789')+visible_height('H0123456789',HEADER_FONT)/2,size,col,align)
 def measured_width(msg,size):
  if not msg: return 0
  return text_metrics(msg,size)[0]
 def visible_prefix(msg,size,width):
  # At 25/30pt ordinary glyphs are much wider than one pixel. Bound work
  # even for multi-megabyte lines or pathological combining sequences.
  msg=msg[:max(0,width*2+32)]; lo=0; hi=len(msg)
  while lo<hi:
   mid=(lo+hi+1)//2
   if measured_width(msg[:mid],size)<=width: lo=mid
   else: hi=mid-1
  return msg[:lo]
 def cursor_window(msg,pos,left,size,width):
  pos=max(0,min(len(msg),pos)); left=max(0,min(left,pos))
  left=max(left,pos-width*2-32)
  if measured_width(msg[left:pos],size)>width:
   lo=left; hi=pos
   while lo<hi:
    mid=(lo+hi)//2
    if measured_width(msg[mid:pos],size)>width: lo=mid+1
    else: hi=mid
   left=lo
  return left
 def draw_keyboard(b=None,offset=0):
  b=keyboard if b is None else b; page=b['page']; editor=b['title']=='EDITOR'; ink=(0,0,0); dark=secondary
  if not editor:
   dim()
   title=b['title'].upper(); th=visible_height(title,28); fh=visible_height('Ágj',32)+40
   h=20+th+20+fh+20; top=(KEYBOARD_TOP-h)//2; fy=top+20+th+20
   box(20,top,984,h,10,card); optical(title,512,top+20+th/2,28,align='center')
   box(40,fy,944,fh,10,selection if b['row']==-1 else secondary)
   if b['row']==-1: box(42,fy+2,940,fh-4,8,secondary)
   v=b['value']; pos=b['cursor']; v='•'*len(v) if b['title']=='ENTER PASSWORD' else v
   size=32; width=904; cy=glyph_center_y('Ágj',size,fy+fh/2)
   if len(v)<=width*2+32 and measured_width(v,size)<=width-2:
    b['input_left']=0; tx=512-measured_width(v,size)//2; shown=v
   else:
    left=cursor_window(v,pos,b.get('input_left',0),size,width-2)
    b['input_left']=left; tx=60; shown=visible_prefix(v[left:left+width*2+32],size,width)
   end=b.get('rename_selection')
   if end is not None:
    n=max(0,min(len(shown),end-b['input_left'])); prefix=shown[:n]; pw=measured_width(prefix,size)
    if pw: box(tx,fy+20,pw,fh-40,0,selection)
    text(prefix,tx,cy,size,ink); text(shown[n:],tx+pw,cy,size)
   else: text(shown,tx,cy,size)
   xx=tx+measured_width(v[b['input_left']:pos],size)
   if cursor_visible and end is None: box(max(60,min(962,xx)),fy+20,2,fh-40,0,tint(white,track))
  box(20,KEYBOARD_TOP,984,KEYBOARD_HEIGHT,10,card)
  for row in range(5):
   for j,(key,x,width) in enumerate(key_rects(page,row,editor)):
    y=KEYBOARD_TOP+20+row*(KEY_HEIGHT+KEY_GAP)+offset; height=KEY_HEIGHT; sel=(row,j)==(b['row'],b['col']); state=b['shift'] if key=='Shift' else 0
    bg=selection if sel or state==2 else (89,89,89) if state==1 else dark
    if state==1 and not sel: bg=(89,89,89)
    fg=ink if bg==selection else white
    box(x,y,width,height,10,bg); cx=x+width//2; cy=y+height//2; ic=tint(fg,bg)
    if key in ('Backspace','Enter','Shift'):
     smooth_icon(key,cx,cy,47 if fg==ink else 46,ic,bool(state))
    elif key=='1234':
     h1=visible_height('1 2',24); h2=visible_height('3 4',24); shift=(h1-h2)/4
     optical('1 2',cx,cy-14+shift,24,fg,'center'); optical('3 4',cx,cy+14+shift,24,fg,'center')
    elif key=='Space': pass
    else: optical('%' if key=='Tab' and not editor else key.upper() if page==0 and b['shift'] else key,cx,cy,36 if len(key)==1 else (26,'bold') if key=='OK' else 24,fg,'center')
  if b.get('accent'):
   key,idx=b['accent']; chars=accents[key]; n=len(chars); cols=min(5,n); rows=(n+4)//5
   _,kx,kw=key_rects(page,b['row'],editor)[b['col']]; step=KEY_HEIGHT+KEY_GAP; w=40+cols*step-KEY_GAP; h=40+rows*step-KEY_GAP
   x=max(20,min(1004-w,kx+kw//2-w//2)); y=max(20,KEYBOARD_TOP+20+b['row']*(KEY_HEIGHT+KEY_GAP)-h-12)
   blend(r,1); color(r,0,0,0,128); fill(r,None); blend(r,0)
   box(x,y,w,h,10,card)
   for i,ch in enumerate(chars):
    row=i//5; count=min(5,n-row*5); row_width=count*step-KEY_GAP
    xx=x+(w-row_width)//2+(i%5)*step; yy=y+20+row*step; sel=i==idx
    box(xx,yy,KEY_HEIGHT,KEY_HEIGHT,10,selection if sel else secondary)
    optical(ch.upper() if b['shift'] else ch,xx+KEY_HEIGHT//2,yy+KEY_HEIGHT//2,36,ink if sel else white,'center')
 editor_footer=768
 def dim():
  blend(r,1); color(r,0,0,0,128); fill(r,None); blend(r,0)
 def clear_renderer_caches():
  clear_text_cache()
  for tx,*_ in smooth_cache.values(): destroy(tx)
  smooth_cache.clear()
  # Renderer destruction frees the actual textures; invalidate Python handles.
  music_note_texture.cache_clear()
 def draw_context_menu(labels,index):
  n=len(labels); row=48; gap=4
  available=768-40
  row=min(row,(available-(n-1)*gap)//n)
  h=40+n*row+(n-1)*gap; top=(768-h)//2
  box(262,top,500,h,10,card)
  for j,label in enumerate(labels):
   yy=top+20+j*(row+gap); sel=j==index; fg=(0,0,0) if sel else white
   if sel: box(282,yy,460,row,10,selection)
   stable(label,302,yy+row//2,26,fg)
 def draw_scene():
  global editor_footer
  color(r,0,0,0,255); clear(r)
  if viewer is not None:
   if viewer['kind'] in ('text','text_view'):
    opened=keyboard is not None
    editor_footer=KEYBOARD_TOP if opened else 768
    draw_view()
    if opened: draw_keyboard()
   else:
    draw_view()
    if keyboard is not None: draw_keyboard()
   if save_choice is not None or dialog is not None:
    dim()
    if save_choice is not None: draw_popup('DISCARD OR SAVE CHANGES?', ['DISCARD','SAVE','CANCEL'],save_choice)
    else: draw_popup(dialog['message'],['CANCEL','OK'] if dialog['cancel'] is not None else ['OK'],dialog['choice'],dialog.get('destination'))
   draw_notice()
   return
  box(511,20,1,728,0,track)
  for i,x,pw in [(0,20,471),(1,532,472)]:
   count_label=str(len(entries[i]))+(' item' if len(entries[i])==1 else ' items')
   path_label=fit_path(paths[i],HEADER_FONT,max(0,pw-text_metrics(count_label,HEADER_SIDE)[0]-20))
   header_text(path_label,x,HEADER_LINE//2,HEADER_FONT); header_text(count_label,x+pw,HEADER_LINE//2,HEADER_SIDE,white,'right')
   box(x,HEADER_LINE,pw,1,0,track)
   if readable[i] and not entries[i]: optical('Empty folder',x+pw//2,(CONTENT_TOP+748)//2,30,white,'center')
   for j,(name,d,size) in enumerate(entries[i][offsets[i]:offsets[i]+VISIBLE_ROWS]):
    item_path=os.path.join(paths[i],name)
    if size is SIZE_PENDING:
     try: size=os.stat(item_path,follow_symlinks=False).st_size
     except OSError: size=None
     entries[i][offsets[i]+j]=(name,d,size)
    span=748-CONTENT_TOP+4; y=CONTENT_TOP+(j*span)//VISIBLE_ROWS; row_h=((j+1)*span)//VISIBLE_ROWS-(j*span)//VISIBLE_ROWS-4; sel=selected[i]==offsets[i]+j; bright=sel and active==i; fg=(0,0,0) if bright else white
    is_marked=item_path in marked; bg=(0,0,0)
    if sel: bg=selection if bright else secondary
    if is_marked: bg=tint((0,0,0) if sel else white,bg,64)
    if sel or is_marked: box(x,y,pw,row_h,10,bg)
    yy=y+row_h//2; tx=x+20+42+20; end=x+pw-20
    draw_file_icon(media_kind(item_path,known_dir=d),x+41,yy,42,tint(fg,bg))
    size_label='Folder' if d else amount(size) if size is not None else 'N/A'
    stable(middle_text(name,27,max(0,end-tx-text_metrics(size_label,20)[0]-20)),tx,yy,27,fg)
    stable(size_label,end,yy,20,fg,'right',reference_size=27)
  if menu:
   dim(); draw_context_menu(menu_labels(),choice)
  if search is not None and search.get('temporary') is None: draw_search()
  if job is not None: draw_job()
  if keyboard is not None: draw_keyboard()
  if job is not None and job['phase']=='confirm':
   dim()
   options=job['conflict_options']; single=len(options)==3
   title='SKIP OR REPLACE EXISTING ITEM?'
   name,source,destination=job['conflict']; name=middle_text(name,25,904)
   draw_popup(title,[option.replace('_',' ').upper() for option in options],job['conflict_choice'],description=name)
  if dialog is not None:
   dim()
   draw_popup(dialog['message'],['CANCEL','OK'] if dialog['cancel'] is not None else ['OK'],dialog['choice'],dialog.get('destination'))
  if script_choice is not None: draw_script_choice()
  if file_choice is not None: draw_option_choice(file_choice)
  if video_choice is not None:
   dim(); draw_video_profiles(video_choice['choice'])
  draw_notice()
 def draw_toast(message):
  message=fit(message,25,944); width=measured_width(message,25)+40; height=visible_height(message,25)+40
  box((1024-width)//2,576-height//2,width,height,10,secondary)
  optical(message,512,576,25,align='center')
 def draw_notice():
  if notice and dialog is None and keyboard is None and job is None and script_choice is None and file_choice is None and video_choice is None:
   draw_toast(notice)

 class RendererInfo(c.Structure):
  _fields_=[('name',c.c_char_p),('flags',c.c_uint32),('num_texture_formats',c.c_uint32),('texture_formats',c.c_uint32*16),('max_texture_width',I),('max_texture_height',I)]
 def renderer_report():
  info=RendererInfo()
  if bind(s,'SDL_GetRendererInfo',I,P,c.POINTER(RendererInfo))(r,c.byref(info))==0:
   print('Renderer:',info.name,'flags:',hex(info.flags),'accelerated:',bool(info.flags&2),'vsync:',bool(info.flags&4),flush=True)
 # Fixed optical reference band, independent of changing file names.
 HEADER_LINE=2*HEADER_PAD+visible_height('H0123456789',HEADER_FONT)
 CONTENT_TOP=HEADER_LINE+1+20
 renderer_report()
 def draw():
  draw_scene()
  present(r)

 for i in range(2): refresh(i)
 ev=c.create_string_buffer(64); hat=0; axis={}; last=0; start=time.monotonic()
 # SDL raw joystick mapping is provisional; keyboard provides fallback.
 keys={1073741906:'up',1073741905:'down',1073741904:'left',1073741903:'right',13:'open',8:'back',27:'exit',ord('r'):'refresh',ord('x'):'mark',ord('y'):'menu'}
 buttons={0:'back',1:'open',2:'mark',3:'menu',4:'pageup',5:'pagedown',6:'colback',7:'colforward',8:'up',9:'down',10:'left',11:'right'}
 accent_hold=None; held_pages={}; audio_holds={}; repeat_delay=.50; repeat_interval=.25; direction_interval=.25
 def repeat_allowed(k):
  if viewer is not None:
   if k in ('colback','colforward'): return viewer['kind'] in ('text','text_view') and dialog is None and save_choice is None and (keyboard is None or not keyboard.get('accent'))
   return dialog is None and keyboard is None and save_choice is None and ((viewer['kind']=='text_view' and k in ('up','down','pageup','pagedown')) or (viewer['kind']=='text' and k in ('pageup','pagedown')))
  return (browsing() or (search is not None and search.get('ready') and not search.get('menu') and search.get('temporary') is None and job is None and dialog is None and keyboard is None)) and k in ('up','down','pageup','pagedown')
 def hold(key,k):
  held_pages.pop(key,None)
  if viewer is not None and viewer['kind']=='audio' and k=='open' and viewer['control'] in (1,3):
   audio_holds.setdefault(key,(viewer,viewer['control'],time.monotonic()+.50,False)); return

  if k in ('up','down','pageup','pagedown','colback','colforward') and repeat_allowed(k): held_pages[key]=(k,time.monotonic()+repeat_delay)
 def release_audio(token):
  entry=audio_holds.pop(token,None)
  if entry is None: return
  v,n,due,fired=entry
  if viewer is v and not fired:
   if time.monotonic()>=due: audio_seek(v,-1 if n==1 else 1)
   else: audio_change(v,-1 if n==1 else 1)
 def browsing(): return (viewer is None or (viewer['kind']=='text' and save_choice is None)) and script_choice is None and file_choice is None and video_choice is None and dialog is None and keyboard is None and job is None and search is None and not menu
 draw(); dirty=True; nextdraw=0; startup_redraw=time.monotonic()+.65
 while True:
  while poll(ev):
   typ=c.c_uint32.from_buffer(ev).value
   if typ==0x100: print('SDL quit event',flush=True); continue
   if typ==0x200: dirty=True
   if time.monotonic()-start<0.6: continue
   k=None
   if typ==0x300:
    k=keys.get(I.from_buffer(ev,20).value)
    if k=='open' and ev.raw[13]: k=None
    if k=='open': hold('key',k)
   elif typ==0x301 and keys.get(I.from_buffer(ev,20).value)=='open':
    release_audio('key')
    if accent_hold and accent_hold[0]=='key':
     _,b,key,due,fired=accent_hold; accent_hold=None
     if keyboard is b and accent_key()==key and not fired:
      if time.monotonic()>=due: open_accent(b,key)
      else: action('open')
   elif typ==0x604:
    token=(I.from_buffer(ev,8).value,ev.raw[12]); held_pages.pop(token,None)
    release_audio(token)
    if accent_hold and accent_hold[0]==token:
     _,b,key,due,fired=accent_hold; accent_hold=None
     if keyboard is b and accent_key()==key and not fired:
      if time.monotonic()>=due: open_accent(b,key)
      else: action('open')
   elif typ==0x603:
    k=buttons.get(ev.raw[12])
    hold((I.from_buffer(ev,8).value,ev.raw[12]),k)
   elif typ==0x602:
    v=ev.raw[13]; token=('hat',I.from_buffer(ev,8).value,ev.raw[12])
    k={1:'up',4:'down',2:'right',8:'left'}.get(v) if v!=hat else None
    if v!=hat: hold(token,k)
    hat=v
   elif typ==0x600:
    a=ev.raw[12]; v=c.c_int16.from_buffer(ev,16).value; direction=1 if v>18000 else -1 if v< -18000 else 0
    if axis.get(a,0)!=direction:
     if direction: k=('down' if direction>0 else 'up') if a in (1,7) else ('right' if direction>0 else 'left') if a in (0,6) else None
     token=('axis',I.from_buffer(ev,8).value,a)
     hold(token,k)
    axis[a]=direction
   if k:
    if k=='open' and accent_key():
     if accent_hold is None: accent_hold=('key' if typ==0x300 else (I.from_buffer(ev,8).value,ev.raw[12]),keyboard,accent_key(),time.monotonic()+.2,False)
    else:
     if accent_hold and k!='open': accent_hold=None
     token='key' if typ==0x300 else (I.from_buffer(ev,8).value,ev.raw[12]) if typ==0x603 else None
     if not (k=='open' and token in audio_holds): action(k)
  if accent_hold:
   token,b,key,due,fired=accent_hold
   if not fired and (keyboard is not b or accent_key()!=key): accent_hold=None
   elif not fired and time.monotonic()>=due:
    open_accent(b,key); accent_hold=(token,b,key,due,True)
  if viewer is None or viewer['kind']!='audio': audio_holds.clear()
  else:
   now=time.monotonic()
   for token,(v,n,due,fired) in list(audio_holds.items()):
    if viewer is not v: audio_holds.pop(token,None); continue
    if now>=due:
     audio_seek(v,-1 if n==1 else 1); audio_holds[token]=(v,n,now+.50,True)
   v=viewer
   if not audio_holds and not v['paused'] and not v['finished'] and now>=v.get('next_audio_poll',0):
    v['next_audio_poll']=now+.10
    if not v['mix'].Mix_PlayingMusic():
     v['finished']=True; dirty=True
     audio_change(v,1,True)
    elif now>=v.get('next_position_sync',0):
     v['next_position_sync']=now+1.
     pos=audio_position(v)
     v['start']=time.monotonic()-pos
  if not any(repeat_allowed(k) for k in ('up','down','pageup','pagedown','colback','colforward')): held_pages.clear()
  else:
   now=time.monotonic()
   for key,(direction,due) in list(held_pages.items()):
    if not repeat_allowed(direction): held_pages.pop(key,None); continue
    if now>=due:
     action(direction); held_pages[key]=(direction,now+(direction_interval if direction in ('up','down') else repeat_interval))
  if startup_redraw and time.monotonic()>=startup_redraw: dirty=True; startup_redraw=0
  if keyboard is not None or (viewer is not None and viewer['kind']=='text'):
   visible=int((time.monotonic()-cursor_epoch)/.5)%2==0
   if visible!=cursor_visible: cursor_visible=visible; dirty=True
  update_job(); update_search(); update_gif()
  if notice and time.monotonic()>=notice_until: set_notice('')
  if dirty or (job is not None and 'visual_ratio' in job and job['visual_ratio'][0]!=job['visual_ratio'][1]) or (time.monotonic()>=nextdraw and ((job is not None and job['phase'] not in ('password','confirm')) or (search is not None and not search.get('ready')) or (viewer is not None and viewer['kind']=='audio' and viewer.get('last_audio_frame')!=audio_frame_key(viewer)))):
   draw(); dirty=False; nextdraw=time.monotonic()+(.15 if job is not None or search is not None or viewer is not None else 1)
  if viewer is not None and viewer['kind']=='audio' and time.monotonic()>=nextdraw:
   nextdraw=time.monotonic()+.15
  time.sleep(.004 if keyboard is not None or notice or job is not None or viewer is not None else .012)
finally:
 if "close_view" in globals(): close_view()
 if globals().get("image_lib") is not None: bind(image_lib,"IMG_Quit",None)()
 for j in joys: bind(s,'SDL_JoystickClose',None,P)(j)
 for f in set(fonts.values())|set(globals().get("face_cache",{}).values()): bind(t,'TTF_CloseFont',None,P)(f)
 if r:
  if "clear_text_cache" in globals(): clear_text_cache()
  for _tx,*_rest in globals().get("smooth_cache",{}).values(): destroy(_tx)
  bind(s,'SDL_DestroyRenderer',None,P)(r)
 if w: bind(s,'SDL_DestroyWindow',None,P)(w)
 t.TTF_Quit()
 s.SDL_Quit()
PY
