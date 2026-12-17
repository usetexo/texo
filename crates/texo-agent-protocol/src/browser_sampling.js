async (read, until, options) => {
  const begin=performance.now(), samples=[];let bytes=0;
  const deadline=options.deadline_ms??(options.until?1000:0), interval=options.interval_ms??50, max=options.max_samples??32;
  for(let i=0;i<max;i++) {
    let timer;
    let observation;
    try {
      observation=await Promise.race([
        Promise.resolve().then(async()=>({value:await read(),met:options.until?!!(await until()):true})),
        new Promise(resolve=>{timer=setTimeout(()=>resolve({expired:true}),Math.max(0,(deadline||1000)-(performance.now()-begin)))})
      ]);
    } catch(error) {
      return {samples,termination:'probe_error',condition_met:false,error:String(error).slice(0,200),clock:'performance.now',source:'page_javascript'};
    } finally {clearTimeout(timer);}
    if(observation.expired) return {samples,termination:'deadline',condition_met:false,late_probe_possible:true,clock:'performance.now',source:'page_javascript'};
    const {value,met}=observation,time=performance.now()-begin;
    const encoded=JSON.stringify(value??null);
    if(encoded.length>2048 || bytes+encoded.length>8192) return {samples,termination:'size_limit',condition_met:false,clock:'performance.now',source:'page_javascript'};
    bytes+=encoded.length;samples.push({elapsed_ms:time,value:value??null});
    if(met) return {samples,termination:options.until?'condition':'sampled',condition_met:true,clock:'performance.now',source:'page_javascript'};
    if(time>=deadline) return {samples,termination:'deadline',condition_met:false,clock:'performance.now',source:'page_javascript'};
    await new Promise(r=>setTimeout(r,Math.min(interval,Math.max(0,deadline-time))));
  }
  return {samples,termination:'sample_limit',condition_met:false,clock:'performance.now',source:'page_javascript'};
}
