import multiprocessing as mp, os, sys, time, queue
def f(q, n, l):
    with l: q.put((n, mp.current_process().name, l.__class__.__name__))
def esce(c): sys.exit(c)
def rotto(): raise RuntimeError("x")
def lungo():
    while True: pass
def dorme(): time.sleep(60)
def somma(v, a, l):
    for _ in range(200):
        with v.get_lock(): v.value += 1
    with l: a[0] += 1.5
def ev(e, c): e.wait(); c.send([1, {"a": 2}]); c.close()
def grande(q): q.put(b"x" * 3000000)
def cond(c, v):
    with c: v.value = 5; c.notify_all()
def figlio(q): l = mp.Lock(); p = mp.Process(target=f, args=(q, 9, l), name="nipote"); p.start(); p.join()
if __name__ == "__main__":
    mp.set_start_method("spawn")
    q, l = mp.Queue(), mp.Lock()
    ps = [mp.Process(target=f, args=(q, i, l), name=f"p{i}") for i in range(4)]
    [p.start() for p in ps]; got = sorted(q.get(timeout=60) for _ in ps); [p.join() for p in ps]; print(got, [p.exitcode for p in ps])
    p = mp.Process(target=esce, args=(5,)); p.start(); p.join(); print(p.exitcode, p.is_alive())
    p = mp.Process(target=rotto); p.start(); p.join(); print(p.exitcode)
    for t in (lungo, dorme):
        p = mp.Process(target=t); p.start(); time.sleep(.5); print(p.is_alive()); p.terminate(); p.join(10); print(p.exitcode)
    v, a = mp.Value("i", 0), mp.Array("d", 3)
    ps = [mp.Process(target=somma, args=(v, a, l)) for _ in range(3)]; [p.start() for p in ps]; [p.join() for p in ps]; print(v.value, list(a), a[:2], len(a))
    e = mp.Event(); r, s = mp.Pipe(False); p = mp.Process(target=ev, args=(e, s)); p.start(); s.close(); print(r.poll(0.05)); e.set(); print(r.recv())
    try: r.recv()
    except EOFError: print("EOF")
    p.join()
    p = mp.Process(target=grande, args=(q,)); p.start(); print(len(q.get())); p.join(); print(p.exitcode)
    c, v = mp.Condition(), mp.Value("i", 0)
    with c:
        p = mp.Process(target=cond, args=(c, v)); p.start(); print(c.wait_for(lambda: v.value == 5, 60))
    p.join()
    p = mp.Process(target=figlio, args=(q,)); p.start(); print(q.get(timeout=60)); p.join()
    try: q.get(timeout=.1)
    except queue.Empty: print("vuota")
    try: mp.Process(target=lambda: 0).start()
    except Exception as x: print(type(x).__name__)
    s = mp.Semaphore(2); print(s.acquire(), s.acquire(), s.acquire(False)); s.release(); rl = mp.RLock(); rl.acquire(); rl.acquire(); rl.release(); rl.release()
    try: rl.release()
    except AssertionError as x: print(x)
    b = mp.BoundedSemaphore(1)
    try: b.release()
    except ValueError as x: print(x)
