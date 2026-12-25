module driver.fs.file_worker;

version (fs_host) version = FileThread;
else version (fs_fatfs) version (FreeRTOS) version = FileThread;
version (FileThread):

import urt.array : Array;
import urt.sync.mutex : Mutex;
import urt.sync.semaphore : Semaphore;
import urt.thread : Thread, thread_join, thread_spawn;

import driver.fs : Runner;
import manager.fs : FileRequest;

nothrow @nogc:


bool acquire_file_worker()
{
    if (_worker || start_worker())
    {
        ++_worker_users;
        return true;
    }
    return false;
}

void release_file_worker()
{
    --_worker_users;
    // The embedded worker stays asleep between mounts. FreeRTOS has no thread_join.
    version (FreeRTOS) {} else
        if (!_worker_users)
            stop_worker();
}

void submit_file_job(Runner runner, void* context, ref FileRequest request)
    => post(Job(runner, context, &request));


private:

struct Job
{
    Runner runner;
    void* context;
    FileRequest* request;
}

__gshared Array!Job _jobs;
__gshared uint _worker_users;
__gshared Thread _worker;
__gshared Mutex _lock;
__gshared Semaphore _wake;

bool start_worker()
{
    if (!_lock.init())
        return false;
    if (_wake.init())
    {
        version (FreeRTOS)
            _worker = thread_spawn(() { work(); }, 8192);
        else
            _worker = thread_spawn(() { work(); });
        if (_worker)
            return true;
        _wake.destroy();
    }
    _lock.destroy();
    return false;
}

version (FreeRTOS) {} else
void stop_worker()
{
    post(Job());
    thread_join(_worker);
    _worker = null;
    _jobs.clear();
    _wake.destroy();
    _lock.destroy();
}

void post(Job job)
{
    _lock.lock();
    _jobs.push_back(job);
    _lock.unlock();
    _wake.signal();
}

void work()
{
    for (;;)
    {
        _wake.wait();
        _lock.lock();
        Job job = _jobs.pop_front();
        _lock.unlock();
        if (!job.request)
            return;
        job.runner(job.context, *job.request);
    }
}
