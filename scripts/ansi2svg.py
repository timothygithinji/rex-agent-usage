"""Turn a frame drawn by agent_usage.lua into an SVG picture: ansi2svg.py FRAME OUT.svg COLUMNS"""
import re,sys,html
src,dst,cols=sys.argv[1],sys.argv[2],int(sys.argv[3])
raw=open(src,encoding='utf-8',newline='').read()
CW,CH,PAD,FS=8.6,20,22,14
lines=raw.split('\r\n')
out=[];row=0
tok=re.compile(r'\x1b\[([0-9;]*)([A-Za-z])')
for line in lines:
    col=0;color='#ececf0';bold=False;pos=0;run='';runx=0
    def flush():
        global run
        if run.strip():
            w=' font-weight="700"' if bold else ''
            out.append(f'<text x="{PAD+runx*CW:.1f}" y="{PAD+row*CH+14:.1f}" fill="{color}"{w} xml:space="preserve" textLength="{len(run)*CW:.1f}" lengthAdjust="spacingAndGlyphs">{html.escape(run)}</text>')
        run=''
    i=0
    while i<len(line):
        m=tok.match(line,i)
        if m:
            flush()
            if m.group(2)=='m':
                ps=m.group(1).split(';')
                if ps==['0'] or ps==['']: color='#ececf0';bold=False
                elif ps==['1']: bold=True
                elif ps[:2]==['38','2']: color='#%02x%02x%02x'%tuple(int(x) for x in ps[2:5])
            i=m.end();continue
        ch=line[i];x=PAD+col*CW;y=PAD+row*CH
        if ch in '━─┃●':
            flush()
            if ch=='━': out.append(f'<rect x="{x:.1f}" y="{y+7:.1f}" width="{CW+0.3:.1f}" height="5" fill="{color}"/>')
            elif ch=='─': out.append(f'<rect x="{x:.1f}" y="{y+9:.1f}" width="{CW+0.3:.1f}" height="1" fill="{color}"/>')
            elif ch=='┃': out.append(f'<rect x="{x+CW/2-1.2:.1f}" y="{y+2:.1f}" width="2.4" height="15" rx="1" fill="{color}"/>')
            else: out.append(f'<circle cx="{x+CW/2:.1f}" cy="{y+9.5:.1f}" r="4" fill="{color}"/>')
        else:
            if not run: runx=col
            run+=ch
        col+=1;i+=1
    flush();row+=1
W=PAD*2+cols*CW;H=PAD*2+row*CH+26
svg=f'''<svg xmlns="http://www.w3.org/2000/svg" width="{W:.0f}" height="{H:.0f}" viewBox="0 0 {W:.0f} {H:.0f}" role="img" aria-label="Agent Usage dashboard preview with sample data">
<rect width="{W:.0f}" height="{H:.0f}" rx="12" fill="#16161a"/>
<rect x="0.5" y="0.5" width="{W-1:.0f}" height="{H-1:.0f}" rx="12" fill="none" stroke="#2c2c34"/>
<circle cx="20" cy="17" r="5.5" fill="#ff5f57"/><circle cx="38" cy="17" r="5.5" fill="#febc2e"/><circle cx="56" cy="17" r="5.5" fill="#28c840"/>
<g transform="translate(0,26)" font-family="ui-monospace,SFMono-Regular,Menlo,Consolas,monospace" font-size="{FS}">
{chr(10).join(out)}
</g></svg>'''
open(dst,'w',encoding='utf-8').write(svg)
