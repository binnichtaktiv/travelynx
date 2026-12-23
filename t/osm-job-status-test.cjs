// SPDX-License-Identifier: AGPL-3.0-or-later
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const source = fs.readFileSync(path.join(__dirname, '../public/static/js/osm-job-status.js'), 'utf8');
const flush=()=>new Promise(resolve=>setImmediate(resolve));

function client(status) {
	let id = 0, requests = 0, writes = 0, html = 'initial', next, domReady, visibility;
	let noticeVisible = ['queued','running'].includes(status);
	const notice = {remove(){noticeVisible=false;}};
	const timers = new Map(), calls = [];
	const root = {
		dataset: {status,url:'/history/reconstruct/status'},
		get innerHTML() {return html;},
		set innerHTML(value) {html=value; writes++;},
		contains: () => false,
	};
	const document = {
		hidden:false, activeElement:null,
		getElementById: key => key === 'osm-job-status' ? root
			: key === 'osm-started-notice' && noticeVisible ? notice : null,
		addEventListener(event, callback) {
			if(event==='DOMContentLoaded') domReady=callback;
			if(event==='visibilitychange') visibility=callback;
		}
	};
	vm.runInNewContext(source,{
		document, AbortController,
		setTimeout(fn,delay) {timers.set(++id,{fn,delay}); return id;},
		clearTimeout(key) {timers.delete(key);},
		fetch: async (url,opt) => {
			requests++; calls.push([url,opt]);
			if(next instanceof Error) throw next;
			return next;
		}
	});
	const response=(status,html)=>({ok:true,status:200,redirected:false,json:async()=>({status,html})});
	async function tick(delay) {
		const entry=[...timers].find(([,timer])=>timer.delay===delay);
		assert.ok(entry, 'scheduled '+delay);
		timers.delete(entry[0]);
		await entry[1].fn();
	}
	domReady();
	return {
		root, timers, calls, document, visibility, tick,
		get requests(){return requests;}, get writes(){return writes;}, get html(){return html;},
		get noticeVisible(){return noticeVisible;},
		next(status,html){next=response(status,html);},
		fail(){next=new Error('offline');},
		expire(){next={ok:false,status:401,redirected:false};},
	};
}

(async () => {
	for(const status of ['none','done','failed']) {
		const idle=client(status);
		assert.equal(idle.timers.size,0,'no scheduled requests for '+status);
		idle.document.hidden=true;
		idle.visibility();
		idle.document.hidden=false;
		idle.visibility();
		await flush();
		assert.equal(idle.requests,0,'visibility changes do not poll idle page');
	}
	const active=client('queued');
	active.next('running','progress 3/17');
	await active.tick(2000);
	assert.equal(active.html,'progress 3/17');
	assert.equal(active.noticeVisible,true,'start notice stays during calculation');
	assert.equal(active.calls[0][0],'/history/reconstruct/status');
	assert.equal(active.calls[0][1].cache,'no-store');
	assert.equal(active.calls[0][1].credentials,'same-origin');
	await active.tick(2000);
	assert.equal(active.writes,1,'unchanged status not rendered again');
	active.fail();
	await active.tick(2000);
	assert.equal(active.html,'progress 3/17','retain previous status on failure');
	assert.equal(active.noticeVisible,true,'temporary request error keeps notice');
	active.next('running','new progress');
	await active.tick(15000);
	active.document.hidden=true;
	active.visibility();
	assert.equal(active.timers.size,0,'hidden document stops polling');
	active.next('done','finished with details');
	active.document.hidden=false;
	active.visibility();
	await flush();
	assert.equal(active.html,'finished with details','resume immediately and render final result');
	assert.equal(active.root.dataset.status,'done');
	assert.equal(active.timers.size,0,'no polling after completion');
	assert.equal(active.noticeVisible,false,'start notice removed after completion');
	const previous=active.requests;
	active.visibility();
	await flush();
	assert.equal(active.requests,previous,'no additional requests after completion');
	const failed=client('running');
	failed.next('failed','failed job');
	await failed.tick(2000);
	assert.equal(failed.timers.size,0,'no polling after failure');
	assert.equal(failed.html,'failed job','final error rendered');
	assert.equal(failed.noticeVisible,false,'start notice removed after job failure');
	const expired=client('running');
	expired.expire();
	await expired.tick(2000);
	assert.equal(expired.timers.size,0,'expired login stops polling');
	expired.visibility();
	await flush();
	assert.equal(expired.requests,1,'no additional requests after expiry');
	console.log('OSM status polling: no idle requests; queued/running updates, final done/failed states, network errors, visibility and auth checked.');
})().catch(err=>{console.error(err); process.exitCode=1;});
