const output = document.querySelector("output")
function check(pass, label) { if (!pass) throw Error(label) }
try {
  check(getComputedStyle(document.body).getPropertyValue("--loaded").trim()==="yes","CSS")
  await document.images[0].decode()
  const res = await fetch("assets/тест 1.json")
  check((await res.json()).ok, "Fetch")
  check((await fetch("missing")).status===404, "404")
  const part = await fetch("/assets/worker.js", {headers: {Range:"bytes=0-3"}})
  check(part.status===206 && await part.text()==="post","Range")
  const n = await new Promise((resolve,reject)=>{
    const worker = new Worker("assets/worker.js")
    worker.onmessage = e => { worker.terminate(); resolve(e.data) }
    worker.onerror = reject
  })
  check(n===42,"Worker")
  const count = Number(localStorage.visits||0)+1
  localStorage.visits=count
  await new Promise((resolve,reject)=>{
    const request = indexedDB.open("blur-test",1)
    request.onupgradeneeded = () => request.result.createObjectStore("test")
    request.onsuccess = () => {
      const tx = request.result.transaction("test","readwrite")
      const store = tx.objectStore("test")
      const old = store.get(1)
      store.put(count,1)
      tx.oncomplete = () => old.result===count-1 || count===1 ? resolve() : reject("IndexedDB")
      tx.onabort = reject
    }
    request.onerror=reject
  })
  output.textContent="OK "+count
} catch (e) { output.textContent="Ошибка "+e }
