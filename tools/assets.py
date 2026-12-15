import pathlib, urllib.request, urllib.parse
from PIL import Image, ImageDraw
root=pathlib.Path.cwd()
emoji=root/'assets/emoji'
brand=root/'assets/brand'
emoji.mkdir(parents=True,exist_ok=True)
brand.mkdir(parents=True,exist_ok=True)
base='https://raw.githubusercontent.com/microsoft/fluentui-emoji/main/'
names=['Books','Studio microphone','Globe showing Europe-Africa','Laptop','Briefcase','Seedling','File folder']
for i,name in enumerate(names):
    path='assets/'+name+'/3D/'+name.lower().replace(' ','_').replace('-','_')+'_3d.png'
    try:
        urllib.request.urlretrieve(base+urllib.parse.quote(path),emoji/f'{i}.png')
    except Exception:
        path='assets/'+name+'/3D/'+name.lower().replace(' ','_')+'_3d.png'
        urllib.request.urlretrieve(base+urllib.parse.quote(path),emoji/f'{i}.png')
    with Image.open(emoji/f'{i}.png') as im: im.verify()
urllib.request.urlretrieve(base+'LICENSE',brand/'Fluent-Emoji-LICENSE.txt')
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
