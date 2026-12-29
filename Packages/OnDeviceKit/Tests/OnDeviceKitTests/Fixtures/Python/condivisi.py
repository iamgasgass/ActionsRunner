import multiprocessing as mp
from multiprocessing import shared_memory
from concurrent.futures import ProcessPoolExecutor, as_completed
def agg(d, l, i): d[i] = i * 2; l.append(i)
def cubo(x): return x ** 3
def shm(n): s = shared_memory.SharedMemory(n); s.buf[0] = 9; s.close()
def male(x): import os; os._exit(3)
if __name__ == "__main__":
    mp.set_start_method("spawn")
    with mp.Manager() as m:
        d, l = m.dict(), m.list(); ps = [mp.Process(target=agg, args=(d, l, i)) for i in range(4)]; [p.start() for p in ps]; [p.join() for p in ps]; print(sorted(d.items()), sorted(l))
    with ProcessPoolExecutor(3) as e:
        print(list(e.map(cubo, range(6), chunksize=2)), sorted(f.result() for f in as_completed([e.submit(cubo, i) for i in range(3)])))
    s = shared_memory.SharedMemory(create=True, size=10); p = mp.Process(target=shm, args=(s.name,)); p.start(); p.join(); print(s.buf[0]); s.close(); s.unlink()
    try:
        with ProcessPoolExecutor(1) as e: e.submit(male, 1).result()
    except Exception as x: print(type(x).__name__)
