import pathlib, urllib.request, urllib.parse, json, io
from PIL import Image, ImageDraw
root=pathlib.Path.cwd()
emoji=root/'assets/emoji'
brand=root/'assets/brand'
emoji.mkdir(parents=True,exist_ok=True)
brand.mkdir(parents=True,exist_ok=True)
base='https://raw.githubusercontent.com/microsoft/fluentui-emoji/main/'
names=['Books','Studio microphone','Globe showing Europe-Africa','Laptop','Briefcase','Seedling','File folder']
def get(url):
    req=urllib.request.Request(url,headers={'User-Agent':'FocusTube-build'})
    with urllib.request.urlopen(req,timeout=10) as response:
        return response.read()
def fallback(i):
    # Original colorful category artwork; independent of remote files.
    im=Image.new('RGBA',(256,256))
    d=ImageDraw.Draw(im)
    d.ellipse((24,218,232,240),fill=(0,0,0,28))
    if i==0:
        for y,c in [(145,'#3b82f6'),(97,'#e65e54'),(49,'#36aa78')]:
            d.rounded_rectangle((37,y,222,y+49),radius=12,fill=c)
            d.rounded_rectangle((57,y+9,214,y+39),radius=5,fill='#fff3dc')
            d.line((64,y+18,203,y+18),fill='#e4d4b8',width=3)
    elif i==1:
        d.rounded_rectangle((92,24,164,154),radius=36,fill='#94a3b8',outline='#475569',width=5)
        for y in range(42,113,13): d.line((107,y,149,y),fill='#475569',width=4)
        d.arc((64,69,192,188),0,180,fill='#475569',width=12)
        d.line((128,187,128,220),fill='#475569',width=13)
        d.rounded_rectangle((88,215,168,228),radius=6,fill='#64748b')
    elif i==2:
        d.ellipse((25,25,231,231),fill='#3098de')
        d.polygon([(85,38),(127,49),(143,80),(119,101),(131,124),(109,142),(90,116),(59,108),(43,75)],fill='#55bd69')
        d.polygon([(155,104),(194,91),(221,112),(214,151),(186,166),(173,203),(144,168),(153,145)],fill='#62c977')
        d.arc((38,38,218,218),200,290,fill='#80cfff',width=9)
    elif i==3:
        d.rounded_rectangle((39,39,217,176),radius=12,fill='#64748b')
        d.rounded_rectangle((49,49,207,164),radius=7,fill='#1e3a5f')
        d.polygon([(39,176),(217,176),(246,212),(10,212)],fill='#b4c1d1')
        d.rounded_rectangle((103,185,153,202),radius=4,fill='#8293a8')
    elif i==4:
        d.rounded_rectangle((91,37,165,93),radius=13,outline='#81502f',width=12)
        d.rounded_rectangle((29,76,227,220),radius=20,fill='#ad6b39')
        d.rounded_rectangle((29,76,227,148),radius=19,fill='#d49250')
        d.rounded_rectangle((112,132,144,163),radius=5,fill='#f8d575')
    elif i==5:
        d.line((128,215,128,96),fill='#299650',width=12)
        d.ellipse((45,43,130,125),fill='#70ca63')
        d.ellipse((125,66,211,139),fill='#39b55a')
        d.ellipse((49,203,207,232),fill='#a66b45')
    else:
        d.rounded_rectangle((21,64,118,118),radius=13,fill='#e7a73a')
        d.rounded_rectangle((21,83,235,220),radius=18,fill='#e7a73a')
        d.rounded_rectangle((27,104,229,216),radius=16,fill='#ffd372')
    return im
license_ok=False
try:
    (brand/'Fluent-Emoji-LICENSE.txt').write_bytes(get(base+'LICENSE'))
    license_ok=True
except Exception as e:
    print('Fluent license unavailable; using original category art:',e)
for i,name in enumerate(names):
    target=emoji/f'{i}.png'
    success=False
    if license_ok:
        folder='assets/'+name+'/3D/'
        stem=name.lower().replace(' ','_')
        urls=[base+urllib.parse.quote(folder+s+'_3d.png') for s in dict.fromkeys([stem,stem.replace('-','_')])]
        try:
            # Resolve the actual upstream filename instead of guessing it.
            api='https://api.github.com/repos/microsoft/fluentui-emoji/contents/'+urllib.parse.quote(folder.rstrip('/'))
            listing=json.loads(get(api))
            urls += [v['download_url'] for v in listing if v.get('name','').lower().endswith('.png') and v.get('download_url')]
        except Exception as e:
            print('Directory lookup unavailable:',name,e)
        for url in dict.fromkeys(urls):
            try:
                with Image.open(io.BytesIO(get(url))) as picture:
                    picture.convert('RGBA').save(target)
                success=True
                break
            except Exception as e:
                print('Asset candidate failed:',name,e)
    if not success:
        fallback(i).save(target)
        print('Original local fallback:',name)
    with Image.open(target) as picture:
        picture.verify()
# Original FocusTube mark: focus frame surrounding a play triangle.
im=Image.new('RGBA',(1024,1024),(19,85,62,255))
draw=ImageDraw.Draw(im)
for y in range(1024):
    t=y/1023
    draw.line((0,y,1024,y),fill=(int(38-18*t),int(158-65*t),int(114-45*t),255))
for x,y,sx,sy in [(286,286,1,1),(738,286,-1,1),(286,738,1,-1),(738,738,-1,-1)]:
    draw.line([(x,y+sy*116),(x,y),(x+sx*116,y)],fill='white',width=46,joint='curve')
    for a,b in [(x,y+sy*116),(x,y),(x+sx*116,y)]:
        draw.ellipse((a-23,b-23,a+23,b+23),fill='white')
draw.polygon([(442,368),(442,656),(682,512)],fill='white')
im.resize((192,192),Image.Resampling.LANCZOS).save(brand/'logo.png')
for folder,sz in [('mdpi',48),('hdpi',72),('xhdpi',96),('xxhdpi',144),('xxxhdpi',192)]:
    dest=root/'android/app/src/main/res'/('mipmap-'+folder)/'ic_launcher.png'
    dest.parent.mkdir(parents=True,exist_ok=True)
    im.resize((sz,sz),Image.Resampling.LANCZOS).save(dest)
