"""Rerun the isolated Swift comparisons for Freefall PR 2732 on Apple silicon.
Run from a clone with both revisions, Xcode 27.2 and the selected developer tools.
The control uses unchanged main code with the merged test source.
The observer adds only print statements in a second, temporary copy.
No working files or Git branch pointers are changed.
"""
import subprocess,sys,os,shutil,tempfile
from pathlib import Path
repo=Path.cwd()
main="97ea463fa60fb9d44dce1b1114b1c0ff58abacb9"
head="64966bae8907dff92b8b608474f36d0ace32c9fe"
tree="018c322348a4f6776cda9fea8ce17fac84f991d7"
file="app/Tests/FreefallCoreTests/CompanionNoticeTests.swift"
selector="aDateInTheModelNameIsNotAnHTTPStatus|theLocalServerHintDoesNotGetProxyAdvice"
observations=[('#expect(busy.short == "The model is busy or out of quota")', 'print("Observed status 429 with dated model =",busy.short)'), ('#expect(lost.short == "Could not reach the model")', 'print("Observed connection failure with 429 in model =",lost.short)'), ('#expect(notice.short == "Start your local model server")', 'print("Observed start advice =",notice.short)')]
def cmd(*args,**kw):return subprocess.check_output(args,cwd=repo,text=True,**kw).strip()
def git(*args):return cmd('git',*args)
def export(tree,folder,paths):
    folder.mkdir(exist_ok=True,parents=True)
    with subprocess.Popen(['git','archive',tree,*paths],cwd=repo,stdout=subprocess.PIPE) as p:
        subprocess.run(['tar','-xf','-','-C',str(folder)],stdin=p.stdout,check=True)
        assert p.wait()==0
def module(tree,target,other=None):
    key=git('rev-parse',tree+':app/Sources/'+target)
    group=cache/(target+'-'+key[:12]+('-'+other.name[-12:] if other else ''))
    group.mkdir(exist_ok=True)
    src='app/Sources/'+target
    obj=group/(target+'.o')
    if obj.exists() and (group/'verified.txt').exists():
        assert (group/'verified.txt').read_text().strip()==key
        return group
    export(tree,group,[src])
    files=sorted((group/src).glob('*.swift'))+sorted((group/src/'UI').glob('*.swift'))
    args=['nice','-n','12','xcrun','swiftc','-swift-version','5','-j1','-Onone','-parse-as-library','-whole-module-optimization','-target','arm64-apple-macos14.0','-module-name',target,'-enable-testing','-emit-module','-emit-module-path',str(group/(target+'.swiftmodule')),'-emit-object','-o',str(obj)]
    if other:args+=['-I',str(other)]
    with (group/'compile.log').open('w') as fp:
        subprocess.run(args+list(map(str,files)),cwd=group,stdout=fp,stderr=subprocess.STDOUT,check=True)
    (group/'verified.txt').write_text(key+'\n')
    return group
def link(tree,folder,test,stem='tests'):
    core=module(tree,'FreefallCore')
    libs=[core]
    if 'FreefallClientTests' in str(test):libs.append(module(tree,'FreefallClient',core))
    runner=folder/'Run.swift'
    runner.write_text('import Testing\n@main struct RunBeforeAndAfter { @MainActor static func main() async { await Testing.__swiftPMEntryPoint() as Never } }\n')
    platform=Path(cmd('xcrun','--sdk','macosx','--show-sdk-platform-path'))
    framework=str(platform/'Developer/Library/Frameworks')
    plugins=Path(cmd('xcode-select','-p'))/'Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/testing'
    args=['nice','-n','12','xcrun','swiftc','-swift-version','5','-j1','-Onone','-parse-as-library','-target','arm64-apple-macos14.0','-module-name','Probe','-F',framework,'-Xlinker','-rpath','-Xlinker',framework,'-Xlinker','-rpath','-Xlinker',str(platform/'Developer/usr/lib'),'-plugin-path',str(plugins)]
    for lib in libs:args+=['-I',str(lib)]
    for name in 'AppKit SwiftUI Carbon Security ScreenCaptureKit AVFoundation Speech ApplicationServices CoreAudio AudioToolbox ServiceManagement'.split():args+=['-framework',name]
    args+=['-o',str(folder/stem),str(runner),str(test),*[str(lib/(lib.name.split('-')[0]+'.o')) for lib in libs]]
    with (folder/'link.log').open('w') as fp:
        subprocess.run(args,cwd=folder,stdout=fp,stderr=subprocess.STDOUT,check=True)

if git("merge-tree","--write-tree",main,head)!=tree:
    raise RuntimeError("Unexpected source combination")
with tempfile.TemporaryDirectory() as tmp:
    cache=Path(tmp)/'compiled'
    cache.mkdir()
    for label,revision,added in [('main',main,tree),('head',head,head),('combined',tree,tree)]:
        folder=Path(tmp)/label
        export(added,folder,[file])
        path=folder/file
        assert git("hash-object",str(path))==git("rev-parse",added+":"+file)
        home=folder/'home'
        home.mkdir()
        env=dict(PATH='/usr/bin:/bin',HOME=str(home),CFFIXED_USER_HOME=str(home),FREEFALL_KEYCHAIN_SERVICE='ai.freefall.offline.test')
        print(label,revision[:8],flush=True)
        for target in ['observe','tests']:
            source=path
            if target=='observe':
                source=folder/'ProbeSources'/path.parent.name/path.name
                source.parent.mkdir(parents=True)
                text=path.read_text()
                for anchor,log in observations:
                    assert text.count(anchor)==1
                    text=text.replace(anchor,log+chr(10)+'        '+anchor)
                source.write_text(text)
            link(revision,folder,source,target)
            run=subprocess.run([str(folder/target),'--filter',selector,'--no-parallel'],cwd=folder,env=env,capture_output=True,text=True,timeout=60)
            result=run.stdout+run.stderr
            for line in result.splitlines():
                if line.startswith('Observed ') or 'Test run with' in line or 'recorded an issue' in line:
                    print(line)
            if run.returncode!=int(label=='main') or 'Test run with 0 tests' in result or 'Test run with' not in result:
                raise RuntimeError("Unexpected regression status for "+label)
            if target=='observe':
                assert 'Observed ' in result
print("Verified the expected baseline failure and both green runs.")
