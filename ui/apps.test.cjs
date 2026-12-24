'use strict';
// Checks the guards that keep a download inside the chosen folder.
process.env.QUANT_APPS_TEST='1';
const test=require('node:test'),assert=require('node:assert'),fs=require('node:fs'),os=require('node:os'),path=require('node:path');
const {github,target,free,isFile}=require('./apps.cjs');
const folder=path.join(os.tmpdir(),'quant-apps-test');
test('only GitHub hosts pass',()=>{
  assert.ok(github('https://github.com/a/b/releases/download/v1/x.exe'));
  assert.ok(github('https://objects.githubusercontent.com/x/x.exe'));
  assert.ok(github('https://github.com.evil.example/x.exe')===false);
  assert.ok(github('http://github.com/x.exe')===false);
  assert.ok(github('https://evil.example/github.com/x.exe')===false);
  assert.ok(github('file:///C:/x.exe')===false);
});
test('a file name cannot leave the folder',()=>{
  assert.equal(target(folder,'PowerToysSetup-0.103.0-x64.exe'),
    path.join(path.resolve(folder),'PowerToysSetup-0.103.0-x64.exe'));
  for(const bad of ['..','.','../x.exe','..\\x.exe','a/../../b.exe','%2e%2e/x.exe',
    '.hidden.exe','x.exe.','con.exe','nul.msi','x.txt','x','',null,'\u0000.exe']){
    assert.equal(target(folder,bad),null,String(bad));
  }
});
test('a name that is taken gets a new number',()=>{
  fs.rmSync(folder,{recursive:true,force:true});
  fs.mkdirSync(folder,{recursive:true});
  const first=path.join(folder,'a.exe');
  assert.equal(free(first),first);
  fs.writeFileSync(first,'');
  assert.equal(free(first),path.join(folder,'a (2).exe'));
  fs.writeFileSync(path.join(folder,'a (2).exe'),'');
  assert.equal(free(first),path.join(folder,'a (3).exe'));
  fs.rmSync(folder,{recursive:true,force:true});
});
test('installers are picked, other files are not',()=>{
  assert.ok(isFile('App-Setup.exe'));
  assert.ok(isFile('App.msi'));
  assert.ok(!isFile('App-macos.exe'));
  assert.ok(!isFile('App.exe.sha256'));
  assert.ok(!isFile('App.tar.gz'));
});
