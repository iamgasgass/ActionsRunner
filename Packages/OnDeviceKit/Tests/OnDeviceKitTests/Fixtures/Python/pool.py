import multiprocessing as mp, os, sys, time
G = []
def quad(x):
    G.append(x); return x * x
def err(x): raise ValueError("no %d" % x)
def init(v):
    global W; W = v
def use(x): return W + x
if __name__ == "__main__":
    mp.set_start_method("spawn")
    with mp.Pool(3) as p:
        print(p.map(quad, range(20)), G)
        print(sorted(p.imap_unordered(quad, range(5))), p.apply_async(quad, (7,)).get(timeout=20), p.starmap(pow, [(2, 3), (3, 2)]))
        try: p.map(err, [1])
        except ValueError as e: print("errore", e)
    with mp.Pool(2, init, (10,)) as p: print(p.map(use, [1, 2]))
    p = mp.Pool(2); p.map_async(time.sleep, [30, 30]); time.sleep(.3); p.terminate(); p.join(); print("chiuso")
