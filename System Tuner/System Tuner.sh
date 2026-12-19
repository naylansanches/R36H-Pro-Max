#!/bin/bash
# System Tuner V20 (CPU/GPU/DMC OPP voltage control; no EmulationStation stop)
set -eu
SELF=$(readlink -f "$0")
if [ "${CPU_TUNER_WORKER:-}" != 1 ]; then
  exec sudo -n systemd-run --wait --unit=cpu-tuner --collect --setenv=CPU_TUNER_WORKER=1 --setenv="CPU_TUNER_FONT_UID=${SUDO_UID:-$(id -u)}" /bin/bash "$SELF" "$@"
fi
exec >/tmp/system_tuner.log 2>&1
printf "System Tuner V20\n"
command -v python3 >/dev/null
D=$(mktemp -d /tmp/cpu-tuner.XXXXXXXX)
cleanup(){ rm -rf "$D"; }
trap cleanup EXIT
trap 'exit 130' INT TERM
cat > "$D/ui.py" <<'CPU_TUNER_PY_EOF'
import errno,hashlib,os,sys,struct,re,glob,ctypes as C,subprocess as S,time,pathlib
P=pathlib.Path

def parse(b):
 h=struct.unpack_from('>10I',b); require(h[0]==0xd00dfeed and h[1]<=len(b),'Validation failed: h[0]==0xd00dfeed and h[1]<=len(b)'); i=h[2]; stack=[]; out={}
 while i<h[2]+h[9]:
  t=struct.unpack_from('>I',b,i)[0]; i+=4
  if t==1:
   e=b.index(0,i);stack.append(b[i:e].decode());i=(e+4)&~3
  elif t==2:stack.pop()
  elif t==3:
   n,o=struct.unpack_from('>II',b,i);i+=8;s=h[3]+o;k=b[s:b.index(0,s)].decode();out[('/'.join(stack),k)]=(i,b[i:i+n]);i=(i+n+3)&~3
  elif t==9:return out
  elif t!=4:raise ValueError('Invalid DTB')
 raise ValueError('Invalid DTB')

def read(p):return P(p).read_text().strip()
base='/sys/devices/system/cpu/cpu0/cpufreq/'
rows=[]; error=''; binning='LX'; dtb=None; original=b''; props={}; lower=upper=0
log=''; verified=False; failure_lines=[]
def require(condition,message):
 if not condition:raise ValueError(message)
BIN_PATTERNS=(r'cpu cpu0: pvtm-volt-sel=(\d+)',r'mali .*: pvtm-volt-sel=(\d+)',r'rockchip-dmc .*: pvtm-volt-sel=(\d+)')
def read_log():
 try:current=S.check_output(['dmesg'],text=True,timeout=5)
 except (OSError,S.SubprocessError) as e:
  print('dmesg unavailable:',repr(e),flush=True);current=''
 if any(not re.findall(pattern,current) for pattern in BIN_PATTERNS):
  try:
   journal=S.check_output(['journalctl','-k','-b','--no-pager','-o','cat'],text=True,timeout=5)
   current+='\n'+journal
   print('Voltage bin source: dmesg + current boot journal',flush=True)
  except (OSError,S.SubprocessError) as e:print('Kernel journal unavailable:',repr(e),flush=True)
 for name,pattern in zip(('CPU','GPU','RAM'),BIN_PATTERNS):
  print(name,'voltage bins:',sorted(set(re.findall(pattern,current))),flush=True)
 return current
def domain_bin(index,boot_log):
 bins=set(re.findall(BIN_PATTERNS[index],boot_log))
 return 'L'+next(iter(bins)) if len(bins)==1 and bins<=set('0123') else 'LX'
def cpu_bin(log):return domain_bin(0,log)
try:binning=cpu_bin(read_log())
except Exception:pass

def identify():
 global dtb,original,props
 names=re.findall(r'^\s*load\s+mmc\s+\S+\s+\$\{dtb_loadaddr\}\s+([\w.-]+\.dtb)\s*$',read('/boot/boot.ini'),re.M)
 require(len(names)==1,'Ambiguous boot DTB');dtb=P('/boot')/names[0];original=dtb.read_bytes()
def integrity():
 global props
 props=parse(original)
def transaction():
 require(not dtb.with_name(dtb.name+'.cpu-tuner.pending').exists(),'Interrupted transaction; recover DTB first')
 for suffix in ('','.original','.bak','.cpu-tuner.pending'):
  require(not dtb.with_name(dtb.name+suffix+'.cpu-tuner.tmp').exists(),'Unfinished temporary DTB: '+suffix)
def hardware():
 require(b'rockchip,rk3326' in props['','compatible'][1].split(b'\0'),'Unsupported SoC')
 require(b'rockchip,rk3326' in P('/sys/firmware/devicetree/base/compatible').read_bytes().split(b'\0'),'Unsupported live SoC')
 for name,node in [('vdd_arm','DCDC_REG2'),('vdd_logic','DCDC_REG1')]:
  regs=[n for (n,k),(o,v) in props.items() if k=='regulator-name' and v.rstrip(b'\0')==name.encode()]
  require(len(regs)==1 and regs[0].endswith('/'+node),'Unsupported '+name)
  live=[P(p) for p in glob.glob('/sys/class/regulator/regulator.*') if read(p+'/name')==name]
  require(len(live)==1 and (live[0]/'of_node').resolve().name==node,'Unknown live '+name)
  require('OF_COMPATIBLE_0=rockchip,rk817' in read(live[0]/'device/uevent').splitlines(),'Unsupported PMIC')
# Only the three known RK3326 consumers and their active voltage bins may be edited.
LIVE_DT=P('/sys/firmware/devicetree/base')
DOMAIN_SPECS=(('CPU','/cpus/cpu@0','/cpu0-opp-table','cpu-supply','vdd_arm'),
              ('GPU','/gpu@ff400000','/gpu-opp-table','mali-supply','vdd_logic'),
              ('RAM','/dmc','/dmc-opp-table','center-supply','vdd_logic'))
DOMAIN_BINS=['LX']*3
# This snapshot is independent of edits to the UI rows.
verified_specs={}
EDIT_MIN=900000
EDIT_MAX=(1400000,1150000,1150000)
VOLTAGE_STEP=12500
def live_property(node,key):return (LIVE_DT/node.lstrip('/')/key).read_bytes()
def checked_property(node,key):
 v=props[node,key][1]
 require(live_property(node,key)==v,'Live DTB mismatch: '+node+'/'+key)
 return v
def checked_u32(node,key):
 v=checked_property(node,key);require(len(v)==4,'Invalid DTB cell: '+key);return struct.unpack('>I',v)[0]
def regulator_node(name):
 regs=[n for (n,k),(o,v) in props.items() if k=='regulator-name' and v.rstrip(b'\0')==name.encode()]
 require(len(regs)==1,'Unknown regulator: '+name);return regs[0]
def checked_link(node,key,target):
 handle=checked_u32(target,'phandle')
 require(handle!=0 and checked_u32(node,key)==handle,'Unexpected '+key+' for '+node)
 matches={n for (n,k),(o,v) in props.items() if k in ('phandle','linux,phandle') and v==struct.pack('>I',handle)}
 require(matches=={target},'Ambiguous DTB phandle')
def shared_consumers():
 # Check both physical DT links and the registered consumer handles. No writes.
 reg=regulator_node('vdd_logic')
 for _,node,table,supply,_ in DOMAIN_SPECS[1:]:
  checked_link(node,supply,reg);checked_link(node,'operating-points-v2',table)
 lines=read('/sys/kernel/debug/regulator/regulator_summary').splitlines()
 matches=[i for i,line in enumerate(lines) if line.split()[:1]==['vdd_logic']]
 require(len(matches)==1,'Unknown shared regulator in runtime summary')
 i=matches[0];indent=len(lines[i])-len(lines[i].lstrip());consumers=[]
 for line in lines[i+1:]:
  if not line.strip():continue
  if len(line)-len(line.lstrip())<=indent:break
  consumers.append(line.split()[0])
 require(consumers.count('dmc')==1 and consumers.count('ff400000.gpu')==1 and set(consumers)<= {'dmc','ff400000.gpu','deviceless'},'Unexpected vdd_logic consumers')
def domain_path(index):
 if index==0:return base.rstrip('/')
 paths=glob.glob('/sys/class/devfreq/'+('ff400000.gpu' if index==1 else 'dmc'))
 require(len(paths)==1,'Unknown devfreq device');return paths[0]
def domain_frequencies(index):
 p=domain_path(index);key='scaling_available_frequencies' if index==0 else 'available_frequencies'
 raw=list(map(int,read(p+'/'+key).split()));factor=1000 if index==0 else 1
 require(raw and len(set(raw))==len(raw) and all(x>0 and x*factor%1000000==0 for x in raw),'Unsupported live OPP frequencies')
 return {x*factor for x in raw}
def check_domain(index,boot_log):
 label,node,table,supply,rail=DOMAIN_SPECS[index]
 bn=domain_bin(index,boot_log)
 reg=regulator_node(rail);checked_link(node,supply,reg);checked_link(node,'operating-points-v2',table)
 require(checked_property(reg,'regulator-name').rstrip(b'\0')==rail.encode(),'Unexpected regulator name')
 lo,hi=(checked_u32(reg,k) for k in ('regulator-min-microvolt','regulator-max-microvolt'))
 require(500000<=lo<=hi<=1500000 and (lo+12499)//12500<=hi//12500,'Unsupported '+label+' regulator limits')
 live=[P(p) for p in glob.glob('/sys/class/regulator/regulator.*') if read(p+'/name')==rail]
 require(len(live)==1 and tuple(int(read(live[0]/k)) for k in ('min_microvolts','max_microvolts'))==(lo,hi),'Live regulator limits mismatch')
 if index!=0:shared_consumers()
 runtime={};active=False
 for line in read(next((p for p in ('/sys/kernel/debug/opp/opp_summary','/sys/kernel/debug/opp_summary') if P(p).is_file()),'/sys/kernel/debug/opp/opp_summary')).splitlines():
  fields=line.split()
  if not fields:continue
  if len(fields)==1:active=fields[0]==('cpu0','platform-ff400000.gpu','platform-dmc')[index]
  elif active and len(fields)==4 and all(x.isdigit() for x in fields):
   rate,target,minimum,maximum=map(int,fields);require(rate not in runtime,'Duplicate runtime OPP');runtime[rate]=(target,minimum,maximum)
 fs=domain_frequencies(index);key='opp-microvolt-'+bn;out=[];seen=set()
 for (n,k),(o,v) in props.items():
  if not n.startswith(table+'/') or k!='opp-hz':continue
  require(len(v)==8,'Unsupported '+label+' OPP frequency format');hz=int.from_bytes(v,'big')
  if hz not in fs:continue
  require(hz not in seen,'Duplicate '+label+' OPP frequency');seen.add(hz)
  checked_property(n,'opp-hz')
  variants=[k for (node,k) in props if node==n and k.startswith('opp-microvolt-')]
  require(bn!='LX' or not variants,'Unable to identify '+label+' voltage bin')
  chosen=key if (n,key) in props else 'opp-microvolt'
  off,val=props[n,chosen];size=len(val)
  require(checked_property(n,chosen)==val and size in (4,12),'Unsupported '+label+' voltage format')
  require(all(live_property(n,k)==props[n,k][1] for k in variants),'Live voltage variants mismatch')
  require(all(re.fullmatch(r'opp-microvolt-L[0-3]',k) for k in variants),'Unknown voltage variant')
  a,l,h=struct.unpack('>III',val) if size==12 else (int.from_bytes(val,'big'),)*3
  require(lo<=l<=a<=h<=hi,'Unsafe '+label+' voltage')
  require(runtime.get(hz)==(a,l,h),'Runtime OPP mismatch: '+label+' '+str(hz))
  out.append([hz//1000000,a,a,off,l,h,size])
 require(seen==fs and out,'Unsupported '+label+' OPP table')
 return sorted(out),'',(lo,hi)
def row_signature(result):
 rr,err,lim=result
 return (tuple(tuple(x[:2]+x[3:]) for x in rr),lim)
def register_domain(index,result,boot_log):
 DOMAIN_BINS[index]=domain_bin(index,boot_log)
 verified_specs[index]=row_signature(result)
def require_shared_pair():
 # A failure in either shared-rail domain must never leave its partner writable.
 if (1 in verified_specs)!=(2 in verified_specs):
  for i in (1,2):verified_specs.pop(i,None);DOMAIN_BINS[i]='LX'
  return False
 return True
def digest(b):return hashlib.sha256(b).digest()
def edit_limits(index):
 require(index in verified_specs,'Component not verified')
 return EDIT_MIN,EDIT_MAX[index]

def warn_inactive_variants():
 # Inactive voltage records are informational only. They are never rewritten.
 for index,(rr,lim) in verified_specs.items():
  table=DOMAIN_SPECS[index][2];active_offsets={r[2] for r in rr}
  lo,hi=lim
  for (node,key),(off,raw) in props.items():
   if not node.startswith(table+'/') or off in active_offsets:continue
   if key!='opp-microvolt' and not key.startswith('opp-microvolt-'):continue
   if len(raw) not in (4,12):
    print('Warning: inactive OPP voltage format:',node,key,flush=True);continue
   a,l,h=struct.unpack('>III',raw) if len(raw)==12 else (int.from_bytes(raw,'big'),)*3
   if not lo<=l<=a<=h<=hi:
    print('Warning: inactive OPP outside original regulator range or invalid order:',node,key,(a,l,h),flush=True)
   elif min(a,l,h)<EDIT_MIN or max(a,l,h)>EDIT_MAX[index]:
    print('Warning: inactive OPP outside editable range:',node,key,(a,l,h),flush=True)

def compatible_backup_limits(index,original_limits,backup_limits):
 # A prior snapshot may differ from the present rail at an unlock endpoint.
 # Accept the older 800/900/950 mV minimum history as well.
 lo,hi=original_limits;clo,chi=backup_limits
 eligible=index==0 or (1 in verified_specs and 2 in verified_specs)
 require(500000<=clo<=chi<=1500000,'Unsafe backup regulator limits')
 require((clo+VOLTAGE_STEP-1)//VOLTAGE_STEP<=chi//VOLTAGE_STEP,'Invalid backup regulator range')
 require(clo==lo or (eligible and ({clo,lo}<={800000,900000,950000} or (min(clo,lo)==EDIT_MIN and max(clo,lo)>EDIT_MIN))),'Unexpected backup regulator minimum')
 require(chi==hi or (eligible and max(chi,hi)==EDIT_MAX[index] and min(chi,hi)<EDIT_MAX[index]),'Unexpected backup regulator maximum')

def validate_backup(candidate):
 cp=parse(candidate);require(len(candidate)==len(original) and cp.keys()==props.keys(),'DTB structure mismatch')
 allowed={};expected=bytearray(original)
 for index,(rr,lim) in verified_specs.items():
  rail=DOMAIN_SPECS[index][4];node=regulator_node(rail);key=(node,'regulator-min-microvolt')
  o,v=props[key];co,cv=cp[key]
  require(co==o and len(cv)==4,'Backup regulator layout mismatch')
  lo,hi=lim;clo=int.from_bytes(cv,'big')
  expected[o:o+4]=cv
  key=(node,'regulator-max-microvolt');o,v=props[key];co,cv=cp[key]
  require(co==o and len(cv)==4,'Backup regulator maximum layout mismatch')
  chi=int.from_bytes(cv,'big')
  compatible_backup_limits(index,(lo,hi),(clo,chi))
  expected[o:o+4]=cv
  for f,a,off,l,h,size in rr:
   require(off not in allowed,'Overlapping voltage properties');allowed[off]=(size,clo,chi)
 for k,(o,v) in props.items():
  co,cv=cp[k];require(co==o and len(cv)==len(v),'DTB layout mismatch')
  if o in allowed:
   size,lo,hi=allowed[o];require(len(cv)==size,'Backup voltage format mismatch')
   a,l,h=struct.unpack('>III',cv) if size==12 else (int.from_bytes(cv,'big'),)*3
   require(lo<=l<=a<=h<=hi,'Unsafe backup voltage')
   expected[o:o+size]=cv
 require(bytes(expected)==candidate,'Unexpected backup DTB changes')
 return cp
def build_candidate(index,edited):
 require(index in verified_specs,'Component not verified')
 sig,lim=verified_specs[index];require(row_signature((edited,'',lim))==(sig,lim),'Edited OPP table mismatch')
 require(index==0 or (1 in verified_specs and 2 in verified_specs),'Shared rail not fully verified')
 lo,hi=edit_limits(index);b=bytearray(original);changes={}
 updates=[r for r in edited if r[1]!=r[2]]
 for f,a,n,o,l,h,size in updates:
  require(type(n) is int and lo<=n<=hi and n%VOLTAGE_STEP==0,'Invalid voltage step or limit')
  require(size in (4,12),'Edited voltage format mismatch')
 if updates:
  # Expand only this rail, only if an edited voltage requires it; never narrow.
  oldlo,oldhi=lim;node=regulator_node(DOMAIN_SPECS[index][4])
  newlo=lo if min(r[2] for r in updates)<oldlo else oldlo
  newhi=hi if max(r[2] for r in updates)>oldhi else oldhi
  for key,before,after in (('regulator-min-microvolt',oldlo,newlo),('regulator-max-microvolt',oldhi,newhi)):
   o,v=props[node,key];require(v==struct.pack('>I',before),'Regulator snapshot mismatch')
   if before!=after:
    raw=struct.pack('>I',after);b[o:o+4]=raw;changes[o]=raw
 for f,a,n,o,l,h,size in updates:
  raw=struct.pack('>III',n,n,n) if size==12 else struct.pack('>I',n)
  b[o:o+size]=raw;changes[o]=raw
 candidate=bytes(b);validate_backup(candidate)
 # Separate strict per-transaction check: exactly the selected properties, with exact values.
 cp=parse(candidate);expected=bytearray(original)
 for k,(o,v) in props.items():
  cv=cp[k][1];require(cv==changes.get(o,v),'Unexpected component voltage change')
  if o in changes:expected[o:o+len(v)]=changes[o]
 require(candidate==bytes(expected),'Unexpected non-property DTB change')
 return candidate

class BootSpace(Exception):pass
class BootReadOnly(Exception):pass

def preflight():
 st=os.statvfs(dtb.parent)
 if st.f_flag & os.ST_RDONLY:raise BootReadOnly("The boot partition is read-only")
 block=st.f_frsize or st.f_bsize
 needed=(3 if not dtb.with_name(dtb.name+'.original').exists() else 2)*((len(original)+block-1)//block)*block+4*block
 if st.f_bavail*block<needed:raise BootSpace("Insufficient storage on the boot partition")

def validate_backups():
 require(dtb.read_bytes()==original,'Active DTB changed externally');transaction()
 for suffix in ('.original','.bak','.cpu-tuner.bak'):
  p=dtb.with_name(dtb.name+suffix)
  if p.exists():validate_backup(p.read_bytes())
def retry_safe():
 try:validate_backups();return True
 except Exception as e:print('Backup/transaction check:',repr(e),flush=True);return False

def atomic(path,data,replace=False):
 tmp=path.with_name(path.name+'.cpu-tuner.tmp')
 owned=False
 try:
  with tmp.open('xb') as fp:
   owned=True;fp.write(data);fp.flush();os.fsync(fp.fileno())
  require(digest(tmp.read_bytes())==digest(data),'Temporary file verification failed')
  require(replace or not path.exists(),'Backup already exists')
  os.replace(tmp,path);owned=False;os.sync()
  require(digest(path.read_bytes())==digest(data),'File verification failed')
 finally:
  if owned:tmp.unlink()

def voltage_step(n,d):
 step=VOLTAGE_STEP; low,high=edit_limits(mode)
 return max(low,min(high,((n//step+1) if d>0 else ((n-1)//step))*step))
def voltage_text(n):return ('%g'%(n/1000))+' mV'

def write_dtb():
 require(mode==0 or (1 in verified_specs and 2 in verified_specs),'Shared rail not fully verified')
 require(mode in verified_specs and rows is domains[mode][0] and not error and dtb and rows and dtb.read_bytes()==original,'DTB or verified domain changed')
 if not dirty():return False
 require(re.findall(r'^\s*load\s+mmc\s+\S+\s+\$\{dtb_loadaddr\}\s+([\w.-]+\.dtb)\s*$',read('/boot/boot.ini'),re.M)==[dtb.name],'Active DTB changed')
 transaction();hardware();preflight();validate_backups()
 fresh_log=read_log()
 # Recheck every verified domain before allowing a new transaction.
 for i,sig in verified_specs.items():
  require(domain_bin(i,fresh_log)==DOMAIN_BINS[i],'Voltage bin changed: '+DOMAIN_SPECS[i][0])
  require(row_signature(check_domain(i,fresh_log))==sig,'OPP table changed: '+DOMAIN_SPECS[i][0])
 require((lower,upper)==verified_specs[mode][1],'Voltage limits changed')
 permanent=dtb.with_name(dtb.name+'.original');backup=dtb.with_name(dtb.name+'.bak');legacy=dtb.with_name(dtb.name+'.cpu-tuner.bak');marker=dtb.with_name(dtb.name+'.cpu-tuner.pending')
 source=permanent.read_bytes() if permanent.exists() else legacy.read_bytes() if legacy.exists() else original
 validate_backup(source);b=build_candidate(mode,rows)
 if b==original:return False
 print('Applying',DOMAIN_SPECS[mode][0],DOMAIN_BINS[mode],[(f,a,n) for f,a,n,*_ in rows if a!=n],flush=True)
 preflight();validate_backups()
 if not permanent.exists():atomic(permanent,source)
 require(digest(permanent.read_bytes())==digest(source),'Permanent backup verification failed')
 atomic(backup,original,True);require(backup.read_bytes()==original,'Previous DTB backup mismatch')
 require(dtb.read_bytes()==original,'Active DTB changed before transaction')
 atomic(marker,(digest(original).hex()+'\n'+digest(b).hex()+'\n').encode())
 require(dtb.read_bytes()==original,'Active DTB changed during transaction')
 atomic(dtb,b,True);require(dtb.read_bytes()==b,'Written DTB mismatch');validate_backup(dtb.read_bytes())
 marker.unlink();os.sync();return True

if '--inspect' in sys.argv:
 try:
  identify();integrity();transaction();hardware();log=read_log();preflight()
  for i in range(3):
   try:
    result=check_domain(i,log);register_domain(i,result,log);print(DOMAIN_SPECS[i][0],DOMAIN_BINS[i],result,flush=True)
   except Exception as e:print(DOMAIN_SPECS[i][0],repr(e),flush=True)
  require(require_shared_pair(),'GPU and RAM must both pass shared-rail verification')
  require(verified_specs,'No compatible components');validate_backups();warn_inactive_variants();print('Backup verification OK',flush=True)
  require(len(verified_specs)==3,'One or more components failed verification')
 except Exception as e:print('Inspection failed:',repr(e),flush=True);sys.exit(1)
 sys.exit()
sdl=C.CDLL('libSDL2-2.0.so.0');ttf=C.CDLL('libSDL2_ttf-2.0.so.0'); ptr=C.c_void_p; I=C.c_int
class Rect(C.Structure):_fields_=[('x',I),('y',I),('w',I),('h',I)]
class Color(C.Structure):_fields_=[('r',C.c_uint8),('g',C.c_uint8),('b',C.c_uint8),('a',C.c_uint8)]
from functools import lru_cache
from collections import OrderedDict
import atexit
@lru_cache(maxsize=256)
def bind(lib,n,r,*a):f=getattr(lib,n);f.restype=r;f.argtypes=a;return f
init=bind(sdl,'SDL_Init',I,C.c_uint32);win=bind(sdl,'SDL_CreateWindow',ptr,C.c_char_p,I,I,I,I,C.c_uint32);ren=bind(sdl,'SDL_CreateRenderer',ptr,ptr,I,C.c_uint32);color=bind(sdl,'SDL_SetRenderDrawColor',I,ptr,*([C.c_uint8]*4));fill=bind(sdl,'SDL_RenderFillRect',I,ptr,C.POINTER(Rect));present=bind(sdl,'SDL_RenderPresent',None,ptr);poll=bind(sdl,'SDL_PollEvent',I,ptr);logical=bind(sdl,'SDL_RenderSetLogicalSize',I,ptr,I,I);blend=bind(sdl,'SDL_SetRenderDrawBlendMode',I,ptr,I);texture=bind(sdl,'SDL_CreateTextureFromSurface',ptr,ptr,ptr);copy=bind(sdl,'SDL_RenderCopy',I,ptr,ptr,ptr,C.POINTER(Rect));free=bind(sdl,'SDL_FreeSurface',None,ptr);destroy=bind(sdl,'SDL_DestroyTexture',None,ptr);openfont=bind(ttf,'TTF_OpenFont',ptr,C.c_char_p,I);render=bind(ttf,'TTF_RenderUTF8_Blended',ptr,ptr,C.c_char_p,Color)
require(init(0x6220)==0,'Validation failed: init(0x6220)==0')
window_handle=r=None; ttf_ready=False; fonts={}; cache=OrderedDict(); gcs=[]; joys=[]
@atexit.register
def release_sdl():
 for item in cache.values():destroy(item[0])
 cache.clear()
 for gc in gcs:bind(sdl,'SDL_GameControllerClose',None,ptr)(gc)
 for joy in joys:bind(sdl,'SDL_JoystickClose',None,ptr)(joy)
 for f in fonts.values():bind(ttf,'TTF_CloseFont',None,ptr)(f)
 if r:bind(sdl,'SDL_DestroyRenderer',None,ptr)(r)
 if window_handle:bind(sdl,'SDL_DestroyWindow',None,ptr)(window_handle)
 if ttf_ready:ttf.TTF_Quit()
 sdl.SDL_Quit()
if os.path.isfile('/opt/inttools/gamecontrollerdb.txt'):
 rw=bind(sdl,'SDL_RWFromFile',ptr,C.c_char_p,C.c_char_p); add=bind(sdl,'SDL_GameControllerAddMappingsFromRW',I,ptr,I); stream=rw(b'/opt/inttools/gamecontrollerdb.txt',b'rb');
 if stream:add(stream,1)
require(ttf.TTF_Init()==0,'Validation failed: ttf.TTF_Init()==0');ttf_ready=True;window_handle=win(b'System Tuner',0,0,1024,768,0x1001);require(window_handle,'Validation failed: window_handle');r=ren(window_handle,-1,2) or ren(window_handle,-1,0);require(r,'Validation failed: r');logical(r,1024,768);blend(r,1)
gfx=C.CDLL('libSDL2_gfx-1.0.so.0')
roundbox=bind(gfx,'roundedBoxRGBA',I,ptr,*([C.c_int16]*5),*([C.c_uint8]*4))
alpha_mod=bind(sdl,'SDL_SetTextureAlphaMod',I,ptr,C.c_uint8)
style=bind(ttf,'TTF_SetFontStyle',None,ptr,I)
def font_paths(pattern):
 return sorted(glob.glob('/usr/share/fonts/**/'+pattern,recursive=True))
closefont=bind(ttf,'TTF_CloseFont',None,ptr)
font_specs=((25,False),(25,True),(30,True),(35,True),(50,True))
def load_family(regular,bold_paths):
 loaded={}
 for size,bold in font_specs:
  f=None
  if bold:
   for path in bold_paths:
    f=openfont(os.fsencode(path),size)
    if f:break
  if not f:
   f=openfont(os.fsencode(regular),size)
   if f and bold:style(f,1)
  if not f:
   for old in loaded.values():closefont(old)
   return None
  loaded[size,bold]=f
 return loaded
# Resolve the system sans-serif family through Fontconfig, once at startup.
def system_font(pattern):
 try:
  import pwd
  env=os.environ.copy()
  uid=int(env.get('CPU_TUNER_FONT_UID',str(os.getuid())))
  env['HOME']=pwd.getpwuid(uid).pw_dir
  for key in ('XDG_CONFIG_HOME','XDG_DATA_HOME','XDG_CACHE_HOME'):
   env.pop(key,None)
  path=S.check_output(['fc-match','-f','%{file}',pattern],stderr=S.DEVNULL,timeout=5,env=env).decode().strip()
  return path if os.path.isfile(path) else None
 except (OSError,S.SubprocessError,UnicodeError,KeyError,ValueError):return None
regular=system_font('sans-serif:style=Regular')
bold=system_font('sans-serif:style=Bold')
if regular:fonts=load_family(regular,[bold] if bold else []) or {}
if not fonts:
 for regular_pattern,bold_pattern in (('DejaVuSans.ttf','DejaVuSans-Bold.ttf'),('*.ttf',None)):
  bold_paths=font_paths(bold_pattern) if bold_pattern else []
  for regular in font_paths(regular_pattern):
   paired=sorted(bold_paths,key=lambda p:os.path.dirname(p)!=os.path.dirname(regular))
   loaded=load_family(regular,paired)
   if loaded:
    fonts=loaded;break
  if fonts:break
if not fonts:raise RuntimeError('No usable system font found')
black=(0,0,0,255);white=(255,255,255,255);card=(19,19,19,255);selected=(191,191,191,255);ink=(0,0,0,255);secondary=(38,38,38,255);disabled_bg=(13,13,13,255)
def box(x,y,w,h,c,radius=10):
 if w<=0 or h<=0:return
 radius=min(radius,(w-1)//2,(h-1)//2)
 if radius>0:roundbox(r,x,y,x+w-1,y+h-1,radius,*c)
 else:blend(r,1 if c[3]<255 else 0);color(r,*c);fill(r,C.byref(Rect(x,y,w,h)))
 blend(r,0)
class Surface(C.Structure):
 _fields_=[('flags',C.c_uint32),('format',ptr),('w',I),('h',I),('pitch',I),('pixels',ptr)]
convert=bind(sdl,'SDL_ConvertSurfaceFormat',ptr,ptr,C.c_uint32,C.c_uint32)
lock_surface=bind(sdl,'SDL_LockSurface',I,ptr); unlock_surface=bind(sdl,'SDL_UnlockSurface',None,ptr)
def ink_bounds(sf):
 rgba=convert(sf,0x16762004,0)
 if not rgba: raise RuntimeError("SDL surface error")
 try:
  if lock_surface(rgba): raise RuntimeError("SDL surface error")
  try:
   v=Surface.from_address(rgba)
   raw=C.string_at(v.pixels,v.pitch*v.h)
   left=v.w; right=0; top=v.h; bottom=0
   for yy in range(v.h):
    al=raw[yy*v.pitch+3:yy*v.pitch+4*v.w:4]
    if not any(al): continue
    lo=next(i for i,a in enumerate(al) if a)
    hi=len(al)-next(i for i,a in enumerate(reversed(al)) if a)
    left=min(left,lo); right=max(right,hi); top=min(top,yy); bottom=yy+1
   return (left,top,right,bottom) if right>left and bottom>top else (0,0,0,0)
  finally: unlock_surface(rgba)
 finally: free(rgba)
def text_item(msg,size,bold,col=white,optical=True):
 key=(str(msg),size,bold,col)
 item=cache.get(key)
 if item is not None:
  cache.move_to_end(key)
  if not optical or item[3] is not None:return item
 # Ink scan only when optical positioning is requested.
 sf=render(fonts[size,bold],key[0].encode(),Color(*col))
 if not sf:return None
 try:
  if item is not None:
   item=(item[0],item[1],item[2],ink_bounds(sf));cache[key]=item;return item
  v=Surface.from_address(sf);ww,hh=v.w,v.h
  bounds=ink_bounds(sf) if optical else None
  tx=texture(r,sf)
 finally:free(sf)
 if not tx:return None
 item=(tx,ww,hh,bounds);alpha_mod(tx,191);cache[key]=item
 if len(cache)>256:destroy(cache.popitem(last=False)[1][0])
 return item
@lru_cache(maxsize=512)
def visible_height(msg,size=20,bold=False):
 item=text_item(msg,size,bold)
 if item is None: return 1
 _,_,_,(_,top,_,bottom)=item
 return max(1,bottom-top)
def optical_text(msg,x,y,size=20,col=white,align='left',bold=False):
 item=text_item(msg,size,bold,col)
 if item is None: return
 tx,ww,hh,(left,top,right,bottom)=item
 # Center or align the visible ink, with integer pixel coordinates.
 xx=round(x-(left+right)/2) if align=='center' else x-right if align=='right' else x-left
 yy=round(y-(top+bottom)/2)
 copy(r,tx,None,C.byref(Rect(xx,yy,ww,hh)))
# Main-card text: natural horizontal bearings and a shared fixed baseline.
ROW_ASCENT=bind(ttf,'TTF_FontAscent',I,ptr)(fonts[25,False])
def baseline_text(msg,x,baseline,col=white,right=False):
 item=text_item(msg,25,False,col,optical=False)
 if item is None:return
 tx,ww,hh,_=item
 copy(r,tx,None,C.byref(Rect(x-ww if right else x,baseline-ROW_ASCENT,ww,hh)))
# Fixed baseline for centered table columns; horizontal alignment uses advance width.
VOLT_HEADER_ASCENT=bind(ttf,'TTF_FontAscent',I,ptr)(fonts[25,True])
def centered_baseline(msg,x,baseline,col=white,bold=False):
 item=text_item(msg,25,bold,col,optical=False)
 if item is None:return
 tx,ww,hh,_=item
 ascent=VOLT_HEADER_ASCENT if bold else ROW_ASCENT
 copy(r,tx,None,C.byref(Rect(round(x-ww/2),round(baseline-ascent),ww,hh)))
def button(s,x,y,w,sel,h=64,enabled=True):
 if enabled:box(x,y,w,h,selected if sel else secondary);optical_text(s,x+w/2,y+h/2,25,col=ink if sel else white,align='center',bold=True)
 else:
  box(x,y,w,h,disabled_bg);optical_text(s,x+w/2,y+h/2,25,col=(128,128,128,255),align='center',bold=True)
def dirty():return any(a!=n for _,a,n,*_ in rows)
joycount=bind(sdl,'SDL_NumJoysticks',I);joyopen=bind(sdl,'SDL_JoystickOpen',ptr,I);isgc=bind(sdl,'SDL_IsGameController',I,I);gcopen=bind(sdl,'SDL_GameControllerOpen',ptr,I);
for i in range(joycount()):
 if isgc(i):
  gc=gcopen(i)
  if gc:gcs.append(gc)
 else:
  joy=joyopen(i)
  if joy:joys.append(joy)
mode=0;screen=0;sel=0;modal=None;ms=1;running=True;scroll=0
names_ui=['CPU','GPU','RAM']
def safe_read(p):
 try:return read(p)
 except Exception:return None
def devpath(name):
 matches=glob.glob('/sys/class/devfreq/'+name)
 return matches[0] if len(matches)==1 else None
gpu=devpath('*.gpu');dmc=devpath('dmc')
domains=[([],'Not verified',(0,0)) for _ in range(3)]
# Thermal zone names are stable for the lifetime of the process.
thermal_paths={}
for p in glob.glob('/sys/class/thermal/thermal_zone*'):
 kind=safe_read(p+'/type')
 if kind in ('soc-thermal','gpu-thermal'):thermal_paths.setdefault(kind,[]).append(p+'/temp')
def model_gpu():
 try:return re.search(r'Mali-[\w-]+',read(gpu+'/device/gpuinfo')).group()
 except Exception:
  try:return re.search(r'Mali-[\w-]+',read(gpu+'/gpuinfo')).group()
  except Exception:return 'N/A'
def ram_type():
 try:
  root=P('/sys/firmware/devicetree/base'); require(b'rockchip,rk3326' in (root/'compatible').read_bytes().split(b'\0'),"Validation failed: b'rockchip,rk3326' in (root/'compatible').read_bytes().split(b'\\0')")
  node=root/'syscon@ff010000'; require(b'rockchip,px30-pmugrf' in (node/'compatible').read_bytes().split(b'\0'),"Validation failed: b'rockchip,px30-pmugrf' in (node/'compatible').read_bytes().split(b'\\0')")
  reg=(node/'reg').read_bytes(); require(len(reg)==16,'Validation failed: len(reg)==16')
  addr,length=struct.unpack('>QQ',reg); require(addr==0xff010000 and length>=0x210,'Validation failed: addr==0xff010000 and length>=0x210')
  fd=os.open('/dev/mem',os.O_RDONLY|os.O_SYNC)
  try:
   import mmap
   with mmap.mmap(fd,mmap.PAGESIZE,access=mmap.ACCESS_READ,offset=addr) as mm:
    v,w=struct.unpack_from('<II',mm,0x208)
  finally:os.close(fd)
  require(v not in (0,0xffffffff) and w>>28 in (2,3),'Validation failed: v not in (0,0xffffffff) and w>>28 in (2,3)')
  # PX30 legacy type field; only positively identified DDR3/LPDDR2/LPDDR3.
  return {3:'DDR3',5:'LPDDR2',6:'LPDDR3'}.get((v>>13)&7,'N/A')
 except Exception as e:
  print('RAM type:',repr(e),flush=True);return 'N/A'
static_info=(('RK3326' if b'rockchip,rk3326' in (safe_read('/sys/firmware/devicetree/base/compatible') or '').encode() else 'N/A')+(' ('+binning+')'),model_gpu(),ram_type())
yellow=(255,255,0,255);red=(255,0,0,255)
def number(p):
 try:return int(read(p))
 except Exception:return None
def level(v,battery=False):
 if v is None:return white
 if battery:return red if v<=20 else yellow if v<=50 else white
 return red if v>=80 else yellow if v>=50 else white
def frequency(p,cpu=False):
 if not p:return ('N/A',white)
 v=number(p+('/scaling_cur_freq' if cpu else '/cur_freq')); mx=number(p+('/scaling_max_freq' if cpu else '/max_freq'))
 if not mx:
  try:mx=max(map(int,read(p+('/scaling_available_frequencies' if cpu else '/available_frequencies')).split()))
  except Exception:pass
 return ('N/A' if v is None else str(v//(1000 if cpu else 1000000))+' MHz',level(v*100//mx if v is not None and mx else None))
def temperature(kind):
 for p in thermal_paths.get(kind,()):
  v=number(p)
  if v is not None:
   deg=round(v/1000);return (str(deg)+'°C',level(deg))
 return ('N/A',white)
bat=next((p for p in glob.glob('/sys/class/power_supply/*') if safe_read(p+'/type')=='Battery'),'/sys/class/power_supply/battery')
gpu_paths=([gpu+'/load'] if gpu else [])+['/sys/devices/platform/ff400000.gpu/utilisation','/sys/class/misc/mali0/device/utilisation']
def cpu_stat():
 try:
  a=list(map(int,read('/proc/stat').splitlines()[0].split()[1:9]));return sum(a),a[3]+a[4]
 except (OSError,ValueError,IndexError):return None
prev_cpu=cpu_stat()
def cpu_usage():
 global prev_cpu
 cur=cpu_stat();old=prev_cpu;prev_cpu=cur
 if cur and old:
  dt=cur[0]-old[0]
  if dt>0:return max(0,min(100,(dt-cur[1]+old[1])*100//dt))
 return None
def gpu_usage():
 for path in gpu_paths:
  try:
   v=int((safe_read(path) or '').split('@')[0].strip().rstrip('%').strip())
   if 0<=v<=100:return v
  except ValueError:pass
 return None
def usage_item(v):return ('N/A' if v is None else str(v)+'%',level(v))
def memory_items():
 mem={}
 for line in (safe_read('/proc/meminfo') or '').splitlines():
  try:
   k,v=line.split(':',1)
   if k in ('MemTotal','MemAvailable'):mem[k]=int(v.split()[0])
  except (ValueError,IndexError):pass
 mt=mem.get('MemTotal');ma=mem.get('MemAvailable')
 mu=mt-ma if mt is not None and ma is not None and 0<=ma<=mt else None
 return (('N/A' if mt is None else f'{mt//1024} MB',white),('N/A' if mu is None else f'{mu//1024} MB',level(mu*100//mt if mu is not None and mt else None)))
def sample():
 bc=number(bat+'/capacity');bc=bc if bc is not None and 0<=bc<=100 else None
 status=safe_read(bat+'/status') or 'N/A';status='N/A' if status.lower()=='unknown' else status
 v=number(bat+'/voltage_now');i=number(bat+'/current_now');watts=None if v is None or i is None or v<=0 else round(abs(v*i)/1e12,2)
 sign=1 if status=='Charging' else -1 if status=='Discharging' else (1 if i>0 else -1 if i<0 else 0) if i is not None else 0
 power=('N/A',white) if watts is None else ('0.00 W',white) if watts==0 else (('+' if sign>0 else '-' if sign<0 else '')+f'{watts:.2f} W',yellow if sign>0 else red if sign<0 else white)
 return (frequency(base.rstrip('/'),True),temperature('soc-thermal'),frequency(gpu),temperature('gpu-thermal'),frequency(dmc),('N/A' if bc is None else str(bc)+'%',level(bc,True)),(status,yellow if status=='Charging' else red if status=='Discharging' else white),power,usage_item(cpu_usage()),usage_item(gpu_usage()),*memory_items(),('N/A' if v is None or v<=0 else f'{v/1e6:.2f} V',white))
VISIBLE_ROWS=7
def scroll_position(offset,selection,count):
 if count<=VISIBLE_ROWS:return 0
 if selection>=count:return count-VISIBLE_ROWS
 return max(0,min(count-VISIBLE_ROWS,selection if selection<offset else max(offset,selection-VISIBLE_ROWS+1)))

def component_focus(preferred=0):
 return preferred if preferred in (0,1,2) and domains[preferred][0] else 3

def component_move(selection,k):
 available=[i for i in (0,1,2) if domains[i][0]]
 if selection not in available and selection!=3:selection=3
 if selection==3:
  return available[0] if k=='up' and available else 3
 if k=='down':return 3
 if k=='left':return next((i for i in available if i>selection),selection)
 if k=='right':return next((i for i in reversed(available) if i<selection),selection)
 return selection

def action(k):
 global screen,sel,modal,ms,running,error,scroll,mode,rows,lower,upper,verified,HOME_LABEL,HOME_BUTTON_W
 if modal:
  if modal=='exit':
   if k in ('left','right'):ms=0 if k=='left' else 1
   elif k=='back' or (k=='ok' and ms==0):modal=None
   elif k=='ok':running=False
   return
  if modal=='verify':return
  if modal=='verification_error':
   if k in ('ok','back'):
    modal=None;screen=2 if verified else 0;sel=3 if verified else 0
   return
  if modal in ('retry','critical','space','readonly'):
   if k in ('ok','back'):
    if modal!='retry':screen=0;sel=0
    else:sel=len(rows)+1
    modal=None
   return
  if k in ('left','right'):ms=0 if k=='left' else 1
  elif k=='back' or (k=='ok' and ms==0):modal=None
  elif k=='ok':
   try:
    if write_dtb():S.run(['sync'],check=True);S.run(['systemctl','reboot'],check=True);running=False
    else:modal=None
   except Exception as e:
    print(repr(e),flush=True)
    safe=retry_safe()
    if not safe:modal='critical'
    elif isinstance(e,BootSpace) or getattr(e,'errno',None)==errno.ENOSPC:modal='space'
    elif isinstance(e,BootReadOnly) or getattr(e,'errno',None)==errno.EROFS:modal='readonly'
    elif isinstance(e,OSError):modal='retry'
    else:modal='critical'
    if modal!='retry':
     error=repr(e);domains[:]=[([],error,(0,0)) for _ in range(3)];verified_specs.clear();verified=False;HOME_LABEL='CHECK COMPATIBILITY';HOME_BUTTON_W=adaptive_width(HOME_LABEL)
    ms=0
  return
 if k=='back':
  if screen==1:
   for row in rows:row[2]=row[1]
   screen=2;sel=component_focus(mode)
  elif screen==2:screen=0;sel=0
  else:modal='exit';ms=1
 elif screen==0:
  if k=='ok':
   if verified:screen=2;sel=3
   else:modal='verify'
 elif screen==2:
  if sel!=3 and not domains[sel][0]:sel=3
  if k in ('up','down','left','right'):sel=component_move(sel,k)
  elif k=='ok' and sel==3:screen=0;sel=0
  elif k=='ok' and domains[sel][0]:
   mode=sel;rows,error,limits=domains[mode];lower,upper=limits;screen=1;sel=0;scroll=0
 elif screen==1:
  count=len(rows); enabled=dirty()
  if k=='up':
   if sel>=count:sel=count-1
   elif sel==0:pass
   else:sel-=1
  elif k=='down':
   if sel>=count:pass
   elif sel==count-1:sel=count+1 if enabled else count-1
   else:sel+=1
  elif k in ('left','right'):
   if sel<count:rows[sel][2]=voltage_step(rows[sel][2],1 if k=='right' else -1)
   elif enabled:sel=count+(k=='right')
  elif k=='ok' and enabled:
   if sel==count:
    for row in rows:row[2]=row[1]
    sel=count-1
   elif sel==count+1 and mode in verified_specs:modal='apply';ms=1
# Main geometry: 20 px title ink margins, 20 px outer/card gaps.
def adaptive_width(label):
 ww=I();hh=I()
 require(bind(ttf,'TTF_SizeUTF8',I,ptr,C.c_char_p,C.POINTER(I),C.POINTER(I))(fonts[25,True],label.encode(),C.byref(ww),C.byref(hh))==0,"Validation failed: bind(ttf,'TTF_SizeUTF8',I,ptr,C.c_char_p,C.POINTER(I),C.POINTER(I))(fonts[25,True],label.encode(),C.byref(ww),C.byref(hh))==0")
 return max(320,ww.value+80)
# Fixed ink reference bands, measured once for the voltage table.
_vh=[text_item(t,25,True)[3] for t in ('FREQUENCY','CURRENT','NEW')]
VOLT_HEADER_TOP=min(b[1] for b in _vh)-VOLT_HEADER_ASCENT
VOLT_HEADER_BOTTOM=max(b[3] for b in _vh)-VOLT_HEADER_ASCENT
_vr=[text_item(t,25,False)[3] for t in ('0123456789 MHz','0123456789. mV')]
VOLT_ROW_TOP=min(b[1] for b in _vr)-ROW_ASCENT
VOLT_ROW_BOTTOM=max(b[3] for b in _vr)-ROW_ASCENT
HOME_LABEL='CHECK COMPATIBILITY'
SELECT_TITLE='CHANGE RAM, GPU OR CPU VOLTAGE?'
HOME_BUTTON_W=adaptive_width(HOME_LABEL)
SELECT_TITLE_H=visible_height(SELECT_TITLE,30,True)
SELECT_INNER=664
SELECT_W=SELECT_INNER+80
SELECT_H=120+SELECT_TITLE_H+180
SELECT_X=(1024-SELECT_W)//2;SELECT_Y=(768-SELECT_H)//2
SELECT_BUTTON_Y=SELECT_Y+80+SELECT_TITLE_H
TITLE_H=visible_height('SYSTEM TUNER',35,True)
MAIN_TOP=40+TITLE_H
MAIN_H=(668-MAIN_TOP-40)//2
MAIN_CARDS=((20,MAIN_TOP,'CPU'),(522,MAIN_TOP,'GPU'),(20,MAIN_TOP+MAIN_H+20,'RAM'),(522,MAIN_TOP+MAIN_H+20,'BATTERY'))
# Home cards: typographic line boxes, independent of visible glyph ink.
font_height=bind(ttf,'TTF_FontHeight',I,ptr)
font_ascent=bind(ttf,'TTF_FontAscent',I,ptr)
font_descent=bind(ttf,'TTF_FontDescent',I,ptr)
CARD_TITLE_ASCENT=font_ascent(fonts[30,True])
CARD_TITLE_H=max(font_height(fonts[30,True]),CARD_TITLE_ASCENT-font_descent(fonts[30,True]))
HOME_ROW_H=max(font_height(fonts[25,False]),ROW_ASCENT-font_descent(fonts[25,False]))
FREE_H=MAIN_H-CARD_TITLE_H-4*HOME_ROW_H
require(FREE_H>=0,'Home typography exceeds card height')
# Keep the approved padding/gap ratio, using integer pixels.
INNER_GAP=round(FREE_H*25/164)
OUTER_PAD=(FREE_H-4*INNER_GAP)//2
MAIN_LAYOUT=[]
for x,y,title in MAIN_CARDS:
 top=y+OUTER_PAD
 baselines=[top+CARD_TITLE_ASCENT]
 cursor=top+CARD_TITLE_H+INNER_GAP
 for _ in range(4):
  baselines.append(cursor+ROW_ASCENT)
  cursor+=HOME_ROW_H+INNER_GAP
 MAIN_LAYOUT.append((x,y,title,tuple(baselines)))
def home_title(msg,x,baseline):
 item=text_item(msg,30,True,optical=False)
 if item is None:return
 tx,ww,hh,_=item
 copy(r,tx,None,C.byref(Rect(round(x-ww/2),baseline-CARD_TITLE_ASCENT,ww,hh)))
@lru_cache(maxsize=32)
def progress_geometry(width,height=20):
 import math
 radius=min(5.,width/2.,height/2.);groups={};pixels=math.ceil(width);edge=min(pixels,math.ceil(radius)+1)
 for yy in range(height):
  if pixels>2*edge:groups.setdefault(64,[]).append((edge,yy,pixels-2*edge,1))
  for xx in sorted(set(range(edge))|set(range(pixels-edge,pixels))):
   hits=0
   for sy in range(8):
    for sx in range(8):
     px=xx+(sx+.5)/8;py=yy+(sy+.5)/8
     if px>=width:continue
     dx=max(0.,radius-px,px-(width-radius));dy=max(0.,radius-py,py-(height-radius))
     hits+=(dx/radius)**2+(dy/radius)**2<=1
   if hits:groups.setdefault(hits,[]).append((xx,yy,1,1))
 return groups
def progress_shape(x,y,width,col,alpha=255):
 if width<=0:return
 for coverage,coords in progress_geometry(width).items():
  aa=(alpha*coverage+32)//64
  blend(r,1 if aa<255 else 0);color(r,*col,aa)
  rects=[Rect(x+xx,y+yy,w,h) for xx,yy,w,h in coords]
  bind(sdl,'SDL_RenderFillRects',I,ptr,C.POINTER(Rect),I)(r,(Rect*len(rects))(*rects),len(rects))
 blend(r,0)
def draw_home():
 optical_text('SYSTEM TUNER BY NAYLAN SANCHES',512,20+TITLE_H/2,35,align='center',bold=True)
 cm,gm,rt=static_info;cf,ct,gf,gt,rf,bc,bs,bp,cu,gu,mt,mu,bv=live
 card_items=((('Model',(cm,white)),('Usage',cu),('Frequency',cf),('Temperature',ct)),(('Model',(gm,white)),('Usage',gu),('Frequency',gf),('Temperature',gt)),(('Total',mt),('Used',mu),('Frequency',rf),('Type',(rt,white))),(('Status',bs),('Level',bc),('Voltage',bv),('Power',bp)))
 for (x,y,title,cy),items in zip(MAIN_LAYOUT,card_items):
  box(x,y,482,MAIN_H,card)
  home_title(title,x+241,cy[0])
  for center,(label,(value,col)) in zip(cy[1:],items):
   baseline_text(label,x+20,center)
   if title=='CPU' and label=='Model' and value.endswith('(LX)'):
    suffix='(LX)';sw=text_item(suffix,25,False,red,optical=False)[1];baseline_text(suffix,x+462,center,red,True);baseline_text(value[:-4],x+462-sw,center,white,True)
   else:baseline_text(value,x+462,center,col,right=True)
 box((1024-HOME_BUTTON_W)//2,668,HOME_BUTTON_W,80,selected);optical_text(HOME_LABEL,512,708,25,col=ink,align='center',bold=True)
def draw_verification(step):
 box(0,0,1024,768,black,0);draw_home();box(0,0,1024,768,(0,0,0,128),0)
 h=visible_height('CHECKING...',30,True);height=140+h;y=(768-height)//2
 box(272,y,480,height,card);optical_text('CHECKING...',512,y+40+h/2,30,align='center',bold=True)
 progress_shape(312,y+80+h,400,(77,77,77));progress_shape(312,y+80+h,40*step,(255,255,255),191);present(r)
def verify_all():
 global rows,error,domains,verified,binning,log,static_info,modal,screen,sel,HOME_LABEL,HOME_BUTTON_W,failure_lines
 verified=False;failure_lines=[];rows=[];domains=[([], 'Not verified',(0,0)) for _ in range(3)];verified_specs.clear();DOMAIN_BINS[:]=['LX']*3
 global_ok=True
 def stage(i,label,fn,critical=True):
  nonlocal global_ok
  try:
   if not global_ok:print(label,'SKIPPED',flush=True);return None
   result=fn();print(label,'OK',flush=True);return result
  except Exception as e:
   print(label,repr(e),flush=True);failure_lines.append(label+': '+(str(e) or 'Verification failed'))
   if critical:global_ok=False
   return None
  finally:
   draw_verification(i)
 def backups():
  # Full structural comparison is deferred until all compatible offsets are known.
  for suffix in ('.original','.bak','.cpu-tuner.bak'):
   p=dtb.with_name(dtb.name+suffix)
   if p.exists():parse(p.read_bytes())
 def soc():
  global log,binning,static_info
  hardware();log=read_log();binning=cpu_bin(log);static_info=(static_info[0].split(' (')[0]+' ('+binning+')',*static_info[1:])
 def component(i):
  result=check_domain(i,log);register_domain(i,result,log);domains[i]=result
 def finalize():
  global rows,error
  rows,error,_=domains[0]
  if not require_shared_pair():
   for i in (1,2):domains[i]=([], 'Shared rail verification failed',(0,0))
   failure_lines.append('GPU and RAM must both pass shared-rail verification')
  require(verified_specs,'No compatible components');validate_backups()
  warn_inactive_variants()
 for i,label,fn in ((1,'Active DTB',identify),(2,'DTB integrity',integrity),(3,'Transactions',transaction),(4,'Backups',backups),(5,'Boot partition',preflight),(6,'SoC and PMIC',soc)):
  stage(i,label,fn)
 for i in range(3):stage(7+i,names_ui[i],lambda i=i:component(i),False)
 stage(10,'Final verification',finalize)
 if not global_ok:domains=[([], 'Safety verification failed',(0,0)) for _ in range(3)];rows=[];verified_specs.clear()
 verified=global_ok and any(d[0] for d in domains)
 HOME_LABEL='CHANGE COMPONENT VOLTAGE' if verified else 'CHECK COMPATIBILITY';HOME_BUTTON_W=adaptive_width(HOME_LABEL)
 if not verified and not failure_lines:failure_lines=['No compatible components']
 modal='verification_error' if failure_lines else None;screen=0 if modal else 2;sel=3 if screen==2 else 0
def error_popup(messages):
 def width(t,size,bold=False):
  ww=I();hh=I()
  if bind(ttf,'TTF_SizeUTF8',I,ptr,C.c_char_p,C.POINTER(I),C.POINTER(I))(fonts[size,bold],t.encode(),C.byref(ww),C.byref(hh))==0:return ww.value
  item=text_item(t,size,bold,optical=False)
  return item[1] if item else 0
 lines=[]
 for message in messages:
  for paragraph in str(message).splitlines():
   line=''
   for word in paragraph.split():
    candidate=(line+' '+word).strip()
    if width(candidate,25)<=904:line=candidate;continue
    if line:lines.append(line);line=''
    while word and width(word,25)>904:
     n=len(word)
     while n>1 and width(word[:n],25)>904:n-=1
     lines.append(word[:n]);word=word[n:]
    line=word
   if line:lines.append(line)
 if not lines:lines=['See log for details']
 title='OPERATION FAILED';th=visible_height(title,30,True)
 while len(lines)>1 and 220+th+sum(visible_height(t,25) for t in lines)+15*(len(lines)-1)>728:lines.pop();lines[-1]='See log for details'
 heights=[visible_height(t,25) for t in lines]
 w=80+min(904,max(320,width(title,30,True),*[width(t,25) for t in lines]))
 h=220+th+sum(heights)+15*(len(lines)-1)
 x=(1024-w)//2;y=(768-h)//2
 box(x,y,w,h,card);y+=40;optical_text(title,512,y+th/2,30,align='center',bold=True);y+=th+30
 for t,hh in zip(lines,heights):optical_text(t,512,y+hh/2,25,align='center');y+=hh+15
 y+=15;box(352,y,320,80,selected);optical_text('OK',512,y+40,25,col=ink,align='center',bold=True)

last_sample=time.monotonic();live=sample();sample_screen=0
startup_redraw=time.monotonic()+.65
ev=C.create_string_buffer(64);last_frame=None
while running:
 now=time.monotonic()
 if startup_redraw and now>=startup_redraw:startup_redraw=0;last_frame=None
 while poll(ev):
  t=struct.unpack_from('I',ev)[0];raw=ev.raw;k=None
  if t==0x200:last_frame=None
  if t==0x100:running=False
  elif t==0x300:k={1073741906:'up',1073741905:'down',1073741904:'left',1073741903:'right',13:'ok',27:'back'}.get(struct.unpack_from('i',raw,20)[0])
  elif t==0x651:k={0:'ok',1:'back',11:'up',12:'down',13:'left',14:'right'}.get(raw[12])
  elif t==0x603 and not gcs:k={0:'ok',1:'back'}.get(raw[12])
  elif t==0x602 and not gcs:k={1:'up',2:'right',4:'down',8:'left'}.get(raw[13])
  if k:
   action(k)
   if screen==1:
    scroll=scroll_position(scroll,sel,len(rows))
 if screen in (0,2) and (sample_screen==1 or now-last_sample>=1):live=sample();last_sample=now
 sample_screen=screen
 frame=(screen,sel,modal,ms,scroll,mode,error,tuple(row[2] for row in rows) if screen==1 else (),live if screen in (0,2) else None)
 if frame!=last_frame:
  last_frame=frame
  box(0,0,1024,768,black,0)
  if screen in (0,2):
   draw_home()
  else: optical_text(names_ui[mode]+' VOLTAGE CONTROL',512,20+visible_height(names_ui[mode]+' VOLTAGE CONTROL',35,True)/2,35,align='center',bold=True)
  if screen==1:
   card_top=40+visible_height(names_ui[mode]+' VOLTAGE CONTROL',35,True)
   card_bottom=648
   box(20,card_top,984,card_bottom-card_top,card)
   visible=min(VISIBLE_ROWS,len(rows));step=min(70,(card_bottom-card_top-71)//visible)
   header_h=VOLT_HEADER_BOTTOM-VOLT_HEADER_TOP
   block_h=header_h+20+visible*step-4
   header_top=card_top+(card_bottom-card_top-block_h)//2
   top=header_top+header_h+20
   for label,x in [('FREQUENCY',170),('CURRENT',512),('NEW',850)]:
    centered_baseline(label,x,header_top-VOLT_HEADER_TOP,bold=True)
   for i,(f,a,n,*_) in enumerate(rows[scroll:scroll+visible]):
    y=top+i*step;active=sel==i+scroll;h=step-4
    if active:box(40,y,944,h,selected)
    for label,x,col in [(str(f)+' MHz',170,white),(voltage_text(a),512,white),(voltage_text(n),850,(255,255,0,255) if n!=a else white)]:centered_baseline(label,x,y+h/2-(VOLT_ROW_TOP+VOLT_ROW_BOTTOM)/2,ink if active else col)
    if active:optical_text('‹',742,y+h/2,50,col=ink,align='center',bold=True);optical_text('›',958,y+h/2,50,col=ink,align='center',bold=True)
   button('RESET',182,668,320,sel==len(rows),80,dirty());button('APPLY',522,668,320,sel==len(rows)+1,80,dirty() and mode in verified_specs)
  elif screen==2:
   box(0,0,1024,768,(0,0,0,128),0)
   box(SELECT_X,SELECT_Y,SELECT_W,SELECT_H,card)
   optical_text(SELECT_TITLE,512,SELECT_Y+40+SELECT_TITLE_H/2,30,align='center',bold=True)
   left=SELECT_X+40
   for i,x,y,w in ((2,left,SELECT_BUTTON_Y,208),(1,left+228,SELECT_BUTTON_Y,208),(0,left+456,SELECT_BUTTON_Y,208),(3,left,SELECT_BUTTON_Y+100,SELECT_INNER)):
    enabled=i==3 or bool(domains[i][0]);active=sel==i
    box(x,y,w,80,(selected if active else secondary) if enabled else disabled_bg)
    optical_text('CANCEL' if i==3 else names_ui[i],x+w/2,y+40,25,col=(ink if active else white) if enabled else (128,128,128,255),align='center',bold=True)
  if modal=='verify':
   draw_verification(0);verify_all();last_frame=None;continue
  elif modal in ('verification_error','retry','critical','space','readonly'):
   box(0,0,1024,768,(0,0,0,128),0)
   error_popup(failure_lines if modal=='verification_error' else [{'retry':'Failed to apply new voltages','critical':'Voltage control disabled for safety','space':'Insufficient storage on the boot partition','readonly':'The boot partition is read-only'}[modal]])
  elif modal:
   box(0,0,1024,768,(0,0,0,128),0)
   title='EXIT?' if modal=='exit' else 'APPLY CHANGES AND REBOOT?';labels=('CANCEL','OK')
   def popup_width(value):
    item=text_item(value,30,True)
    return item[3][2]-item[3][0] if item else 0
   lines=[];line=''
   for word in title.split():
    candidate=(line+' '+word).strip()
    if line and popup_width(candidate)>904:lines.append(line);line=word
    else:line=candidate
   if line:lines.append(line)
   metrics=[(popup_width(line),visible_height(line,30,True)) for line in lines]
   block=sum(h for w,h in metrics)+20*(len(lines)-1)
   buttons_w=sum(adaptive_width(label) for label in labels)+20*(len(labels)-1)
   width=80+max([buttons_w]+[w for w,h in metrics]);height=200+block
   top=(768-height)//2;box((1024-width)//2,top,width,height,card)
   y=top+40
   for line,(w,h) in zip(lines,metrics):
    optical_text(line,512,y+h/2,30,align='center',bold=True);y+=h+20
   x=(1024-buttons_w)//2
   for i,label in enumerate(labels):
    w=adaptive_width(label);active=len(labels)==1 or ms==i
    box(x,top+80+block,w,80,selected if active else secondary)
    optical_text(label,x+w/2,top+120+block,25,col=ink if active else white,align='center',bold=True)
    x+=w+20
  present(r)
 time.sleep(.033)
CPU_TUNER_PY_EOF
export SDL_GAMECONTROLLERCONFIG_FILE=/opt/inttools/gamecontrollerdb.txt
export XDG_RUNTIME_DIR=/run/user/1000
[ ! -f /lib/aarch64-linux-gnu/libmali-bifrost-g31-rxp0-gbm.so ] || export SDL_VIDEO_EGL_DRIVER=/lib/aarch64-linux-gnu/libmali-bifrost-g31-rxp0-gbm.so
if [ -e /dev/dri/card0 ]; then export SDL_VIDEODRIVER=kmsdrm SDL_VIDEO_KMSDRM_DRM_DEVICE=/dev/dri/card0; elif [ -e /dev/dri/card1 ]; then export SDL_VIDEODRIVER=kmsdrm SDL_VIDEO_KMSDRM_DRM_DEVICE=/dev/dri/card1; else export SDL_VIDEODRIVER=fbdev SDL_FBDEV=/dev/fb0; fi
# Leave EmulationStation lifecycle to its launcher.
[ "${1:-}" = --inspect ] || chvt 1 2>/dev/null || true
python3 -u "$D/ui.py" "$@"
exit 0
