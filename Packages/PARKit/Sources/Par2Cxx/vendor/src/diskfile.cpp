//  This file is part of par2cmdline (a PAR 2.0 compatible file verification and
//  repair tool). See http://parchive.sourceforge.net for details of PAR 2.0.
//
//  Copyright (c) 2003 Peter Brian Clements
//  Copyright (c) 2019 Michael D. Nahas
//
//  par2cmdline is free software; you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation; either version 2 of the License, or
//  (at your option) any later version.
//
//  par2cmdline is distributed in the hope that it will be useful,
//  but WITHOUT ANY WARRANTY; without even the implied warranty of
//  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
//  GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License
//  along with this program; if not, write to the Free Software
//  Foundation, Inc., 59 Temple Place, Suite 330, Boston, MA  02111-1307  USA

#include "libpar2internal.h"
#include <deque> // MODERNPAR PATCH (see VENDORED.txt)
#include <functional> // MODERNPAR PATCH (see VENDORED.txt)

#ifdef _MSC_VER
#ifdef _DEBUG
#undef THIS_FILE
static char THIS_FILE[]=__FILE__;
#define new DEBUG_NEW
#endif
#endif

#if defined(__FreeBSD_kernel__)
#include <sys/disk.h>
#define BLKGETSIZE64 DIOCGMEDIASIZE
#endif

#if !defined(_WIN32) && !defined(O_NOFOLLOW)
#define O_NOFOLLOW 0
#endif


#ifdef _WIN32
/////////////////////////////////////////////////////////////////////////////////////////////////////////////////

#include "utf8.h"
#include <cwctype>

#define OffsetType __int64
#define MaxOffset 0x7fffffffffffffffI64

DiskFile::DiskFile(std::ostream &sout, std::ostream &serr, std::mutex &serr_lock)
: sout(&sout)
, serr(&serr)
, serr_lock(&serr_lock)
{
  filename = "";
  filesize = 0;
  offset = 0;

  hFile = INVALID_HANDLE_VALUE;

  exists = false;
}


DiskFile::~DiskFile(void)
{
  if (hFile != INVALID_HANDLE_VALUE)
    ::CloseHandle(hFile);
}

bool DiskFile::CreateParentDirectory(std::string _pathname)
{
  // do we have a path separator in the filename ?
  std::string::size_type where;
  if (std::string::npos != (where = _pathname.find_last_of(PATHSEP)) ||
      std::string::npos != (where = _pathname.find_last_of(ALTPATHSEP)))
  {
    std::string path = _pathname.substr(0, where);

    // Handle Windows root path (e.g., "C:" or empty path from "\file")
    // If path is empty or is a drive letter (e.g., "C:"), the root already exists
    if (path.empty() ||
        (path.length() == 2 && path[1] == ':'))
    {
      return true;
    }

    std::wstring wpath = utf8::Utf8ToWide(path);

    struct _stati64 st;
    if (_wstati64(wpath.c_str(), &st) == 0)
      return true; // let the caller deal with non-directories

    if (!DiskFile::CreateParentDirectory(path))
      return false;

    if (!CreateDirectoryW(wpath.c_str(), NULL))
    {
      DWORD error = ::GetLastError();

      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << "Could not create the " << path << " directory: " << ErrorMessage(error) << std::endl;

      return false;
    }
  }
  return true;
}

// Create new file on disk and make sure that there is enough
// space on disk for it.
bool DiskFile::Create(std::string _filename, u64 _filesize)
{
  assert(hFile == INVALID_HANDLE_VALUE);

  filename = _filename;
  filesize = _filesize;

  if (!DiskFile::CreateParentDirectory(filename))
    return false;

  // Create the file
  std::wstring wfilename = utf8::Utf8ToWide(_filename);
  hFile = ::CreateFileW(wfilename.c_str(), GENERIC_READ | GENERIC_WRITE, 0, NULL, CREATE_NEW, 0, NULL);
  if (hFile == INVALID_HANDLE_VALUE)
  {
    DWORD error = ::GetLastError();

    std::lock_guard<std::mutex> lock(*serr_lock);
    *serr << "Could not create \"" << _filename << "\": " << ErrorMessage(error) << std::endl;

    return false;
  }

  if (filesize > 0)
  {
    // Seek to the end of the file
    LONG* ptrfilesize = (LONG*)&filesize;
    LONG lowoffset = ptrfilesize[0];
    LONG highoffset = ptrfilesize[1];

    if (INVALID_SET_FILE_POINTER == SetFilePointer(hFile, lowoffset, &highoffset, FILE_BEGIN))
    {
      DWORD error = ::GetLastError();

      {
        std::lock_guard<std::mutex> lock(*serr_lock);
        *serr << "Could not set size of \"" << _filename << "\": " << ErrorMessage(error) << std::endl;
      }

      ::CloseHandle(hFile);
      hFile = INVALID_HANDLE_VALUE;
      ::DeleteFileW(wfilename.c_str());

      return false;
    }

    // Set the end of the file
    if (!::SetEndOfFile(hFile))
    {
      DWORD error = ::GetLastError();

      {
        std::lock_guard<std::mutex> lock(*serr_lock);
        *serr << "Could not set size of \"" << _filename << "\": " << ErrorMessage(error) << std::endl;
      }

      ::CloseHandle(hFile);
      hFile = INVALID_HANDLE_VALUE;
      ::DeleteFileW(wfilename.c_str());

      return false;
    }
  }

  offset = filesize;

  exists = true;
  return true;
}

// Write some data to disk

bool DiskFile::Write(u64 _offset, const void *buffer, size_t length, LengthType maxlength)
{
  assert(hFile != INVALID_HANDLE_VALUE);

  if (offset != _offset)
  {
    LONG* ptroffset = (LONG*)&_offset;
    LONG lowoffset = ptroffset[0];
    LONG highoffset = ptroffset[1];

    // Seek to the required offset
    if (INVALID_SET_FILE_POINTER == SetFilePointer(hFile, lowoffset, &highoffset, FILE_BEGIN))
    {
      DWORD error = ::GetLastError();

      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << "Could not write " << (u64)length << " bytes to \"" << filename << "\" at offset " << _offset << ": " << ErrorMessage(error) << std::endl;

      return false;
    }
    offset = _offset;
  }


  while (length > 0) {

    DWORD write;
    if (length > maxlength)
      write = maxlength;
    else
      write = (LengthType) length;
    DWORD wrote = 0;

    // Write the data
    if (!::WriteFile(hFile, buffer, write, &wrote, NULL))
    {
      DWORD error = ::GetLastError();

      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << "Could not write " << write << " bytes to \"" << filename << "\" at offset " << _offset << ": " << ErrorMessage(error) << std::endl;

      return false;
    }

    if (wrote != write)
    {
      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << "INFO: Incomplete write to \"" << filename << "\" at offset " << _offset << ".  Expected to write " << write << " bytes and wrote " << wrote << " bytes." << std::endl;
    }

    offset += wrote;
    length -= wrote;
    buffer = ((char *) buffer) + wrote;

    if (filesize < offset)
    {
      filesize = offset;
    }
  }

  return true;
}

// Open the file

bool DiskFile::Open(const std::string &_filename, u64 _filesize)
{
  assert(hFile == INVALID_HANDLE_VALUE);

  filename = _filename;
  filesize = _filesize;

  std::wstring wfilename = utf8::Utf8ToWide(_filename);
  hFile = ::CreateFileW(wfilename.c_str(), GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
  if (hFile == INVALID_HANDLE_VALUE)
  {
    DWORD error = ::GetLastError();

    switch (error)
    {
    case ERROR_FILE_NOT_FOUND:
    case ERROR_PATH_NOT_FOUND:
      break;
    default:
      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << "Could not open \"" << _filename << "\": " << ErrorMessage(error) << std::endl;
    }

    return false;
  }

  offset = 0;
  exists = true;

  return true;
}

// Read some data from disk

bool DiskFile::Read(u64 _offset, void *buffer, size_t length, LengthType maxlength)
{
  assert(hFile != INVALID_HANDLE_VALUE);

  if (offset != _offset)
  {
    LONG* ptroffset = (LONG*)&_offset;
    LONG lowoffset = ptroffset[0];
    LONG highoffset = ptroffset[1];

    // Seek to the required offset
    if (INVALID_SET_FILE_POINTER == SetFilePointer(hFile, lowoffset, &highoffset, FILE_BEGIN))
    {
      DWORD error = ::GetLastError();

      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << "Could not read " << (u64)length << " bytes from \"" << filename << "\" at offset " << _offset << ": " << ErrorMessage(error) << std::endl;

      return false;
    }
    offset = _offset;
  }

  while (length > 0) {

    DWORD want;
    if (length > maxlength)
      want = maxlength;
    else
      want = (LengthType)length;
    DWORD got = 0;

    // Read the data
    if (!::ReadFile(hFile, buffer, want, &got, NULL))
    {
      DWORD error = ::GetLastError();

      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << "Could not read " << (u64)length << " bytes from \"" << filename << "\" at offset " << _offset << ": " << ErrorMessage(error) << std::endl;

      return false;
    }

    if (want != got)
    {
      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << "Incomplete read from \"" << filename << "\" at offset " << offset << ".  Tried to read " << want << " bytes and received " << got << " bytes." << std::endl;
    }

    offset += got;
    length -= got;
    buffer = ((char *) buffer) + got;

    // write updates filesize.  Do we want to do that here?
  }

  return true;
}

void DiskFile::Close(void)
{
  if (hFile != INVALID_HANDLE_VALUE)
  {
    ::CloseHandle(hFile);
    hFile = INVALID_HANDLE_VALUE;
  }
}

std::string DiskFile::GetCanonicalPathname(std::string filename)
{
  std::wstring wfilename = utf8::Utf8ToWide(filename);

  // First call to get required buffer size
  DWORD length = GetFullPathNameW(wfilename.c_str(), 0, nullptr, nullptr);
  if (length == 0) 
  {
    return filename; 
  }

  // Allocate buffer with required size
  auto wfullname = std::make_unique<wchar_t[]>(length);

  // Second call to get the actual path
  length = GetFullPathNameW(wfilename.c_str(), length, wfullname.get(), nullptr);
  if (length == 0)
  {
    return filename;
  }

  wfullname[0] = towupper(wfullname[0]);
  std::replace(wfullname.get(), wfullname.get() + length, L'/', L'\\');

  return utf8::WideToUtf8(wfullname.get());
}

std::unique_ptr< std::list<std::string> > DiskFile::FindFiles(std::string path, std::string wildcard, bool recursive)
{
  // check path, if not ending with path separator, add one
  char pathend = *path.rbegin();
  if (pathend != PATHSEP[0])
  {
    path += PATHSEP;
  }
  std::list<std::string> *matches = new std::list<std::string>;

  std::wstring wwildcard = utf8::Utf8ToWide(path + wildcard);
  WIN32_FIND_DATAW fd;
  HANDLE h = ::FindFirstFileW(wwildcard.c_str(), &fd);
  if (h != INVALID_HANDLE_VALUE)
  {
    do
    {
      if (0 == (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY))
      {
        matches->push_back(path + utf8::WideToUtf8(fd.cFileName));
      }
      else if (recursive == true)
      {
        if (fd.cFileName[0] == '.') {
          continue;
        }

        std::string nwwildcard="*";
	std::unique_ptr< std::list<std::string> > dirmatches(
						 DiskFile::FindFiles(path + utf8::WideToUtf8(fd.cFileName), nwwildcard, true)
						 );

        // append without requiring ordering
        matches->splice(matches->end(), *dirmatches);
      }
    } while (::FindNextFileW(h, &fd));
    ::FindClose(h);
  }

  return std::unique_ptr< std::list<std::string> >(matches);
}

u64 DiskFile::GetFileSize(std::string filename)
{
  std::wstring wfilename = utf8::Utf8ToWide(filename);
  struct _stati64 st;
  if ((0 == _wstati64(wfilename.c_str(), &st)) && (0 != (st.st_mode & S_IFREG)))
  {
    return st.st_size;
  }
  else
  {
    return 0;
  }
}

bool DiskFile::FileExists(std::string filename)
{
  std::wstring wfilename = utf8::Utf8ToWide(filename);
  struct _stati64 st;
  return ((0 == _wstati64(wfilename.c_str(), &st)) && (0 != (st.st_mode & _S_IFREG))); 
}

/////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#else // !_WIN32
/////////////////////////////////////////////////////////////////////////////////////////////////////////////////

#ifdef HAVE_FSEEKO
# define OffsetType off_t
# define MaxOffset ((off_t)0x7fffffffffffffffULL)
# define fseek fseeko
#else
# if _FILE_OFFSET_BITS == 64
#  define OffsetType unsigned long long
#  define MaxOffset 0x7fffffffffffffffULL
# else
#  define OffsetType long
#  define MaxOffset 0x7fffffffUL
# endif
#endif


DiskFile::DiskFile(std::ostream &sout, std::ostream &serr, std::mutex &serr_lock)
: sout(&sout)
, serr(&serr)
, serr_lock(&serr_lock)
{
  //filename;
  filesize = 0;
  offset = 0;

  file = 0;

  exists = false;
}


DiskFile::~DiskFile(void)
{
  if (file != 0)
    fclose(file);
}

// MODERNPAR PATCH (see VENDORED.txt): the folder holding `path`, reached from `containfd` one
// component at a time without ever leaving it. Each component is looked at with fstatat
// (AT_SYMLINK_NOFOLLOW): a folder is opened with openat(O_SEARCH | O_NOFOLLOW) and the walk
// goes on from that descriptor; a symbolic link is read and its target walked in its place
// from the current folder (at most 32 links per path). A link target that is absolute, or
// that climbs above the set's folder with "..", is followed only back into the folder: it is
// resolved by the kernel outside the folder (read-only, O_SEARCH), and whether a folder it
// reaches is the set's folder or below it is decided by identity (device and inode, against
// the root descriptor and the root's ancestry), never by spelling. The last component is
// followed the same way when `followfinal` (reads), and left as the entry itself otherwise
// (create, rename, delete). Missing folders are made with mkdirat when `create`. Returns the
// parent folder's descriptor (the caller closes it) and the last component in `leaf`, or -1
// with errno set. A refusal (the path leads out, a link points at nothing, the walk cannot go
// on) sets `refusal` and, unless `quietrefusal`, prints it; an answer a plain path lookup would
// also have given (ENOENT, EACCES, EPERM, ENOTDIR) prints nothing and is not a refusal.
// MODERNPAR PATCH (see VENDORED.txt): the exclusive rename Rename(void) moves a file aside
// with. Only the test helper ever points it elsewhere, to make the volume look unable to
// rename exclusively.
int (*modernpar_exclusive_rename)(int, const char *, int, const char *, unsigned int) = renameatx_np;

int DiskFile::ResolveContained(const std::string &path, bool followfinal, bool create, std::string &leaf)
{
  struct Entry
  {
    std::string name; // empty: reached by identity, cannot be reopened by name
    int fd;           // -1: released, reopened by name from the nearest held folder
  };
  // At most this many folder descriptors held per walk besides the root: a deep tree walked
  // on several file threads at once must not run the process out of descriptors.
  const size_t held = 8;
  struct Walk
  {
    std::vector<Entry> e;
    ~Walk() { for (size_t i = 1; i < e.size(); i++) if (e[i].fd >= 0) close(e[i].fd); }
    void reset() { while (e.size() > 1) { if (e.back().fd >= 0) close(e.back().fd); e.pop_back(); } }
    void trim(size_t keep)
    {
      size_t from = e.size() > keep ? e.size() - keep : 1;
      for (size_t i = 1; i < from; i++)
      {
        if (e[i].fd >= 0 && !e[i].name.empty())
        {
          close(e[i].fd);
          e[i].fd = -1;
        }
      }
    }
    // The top folder's descriptor, reopening released levels by name (never through a link).
    int top(size_t keep)
    {
      if (e.back().fd >= 0)
        return e.back().fd;
      size_t j = e.size() - 1;
      while (e[j].fd < 0)
        j--;
      for (size_t k = j + 1; k < e.size(); k++)
      {
        e[k].fd = openat(e[k - 1].fd, e[k].name.c_str(), O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (e[k].fd < 0)
          return -1;
      }
      int fd = e.back().fd;
      trim(keep);
      return fd;
    }
  } walk;
  walk.e.push_back(Entry{std::string(), containfd});

  refusal.clear();
  auto refuse = [&](const std::string &why, int error) -> int
  {
    refusal = why;
    if (error != 0)
      refusal += std::string(" (") + strerror(error) + ")";
    if (!quietrefusal)
    {
      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << "Refusing to use " << path << ": " << refusal << std::endl;
    }
    errno = error != 0 ? error : EPERM;
    return -1;
  };
  auto absent = [&](int error) -> int
  {
    errno = error;
    return -1;
  };
  // What a plain path lookup would simply not find: no such entry, no permission, not a folder,
  // and a name the volume cannot hold (too long, or not text it accepts).
  auto plainerror = [](int error)
  {
    return error == ENOENT || error == EACCES || error == EPERM || error == ENOTDIR ||
           error == ENAMETOOLONG || error == EILSEQ || error == EINVAL;
  };
  auto split = [](const std::string &text, std::deque<std::string> &into, bool front)
  {
    std::vector<std::string> parts;
    std::string::size_type start = 0;
    for (;;)
    {
      std::string::size_type slash = text.find('/', start);
      parts.push_back(text.substr(start, slash == std::string::npos ? std::string::npos : slash - start));
      if (slash == std::string::npos)
        break;
      start = slash + 1;
    }
    if (front)
      into.insert(into.begin(), parts.begin(), parts.end());
    else
      into.insert(into.end(), parts.begin(), parts.end());
  };
  auto joined = [](const std::deque<std::string> &parts)
  {
    std::string out;
    for (std::deque<std::string>::const_iterator part = parts.begin(); part != parts.end(); ++part)
      out += (part == parts.begin() ? "" : "/") + *part;
    return out;
  };

  if (containfd < 0 || path.size() <= containroot.size() || path.compare(0, containroot.size(), containroot) != 0)
    return refuse("it is not inside the set's folder", EINVAL);

  struct stat rootst;
  if (fstat(containfd, &rootst) != 0)
    return refuse("the set's folder could not be examined", errno);
  auto isroot = [&](const struct stat &st) { return st.st_dev == rootst.st_dev && st.st_ino == rootst.st_ino; };

  std::deque<std::string> queue;
  split(path.substr(containroot.size()), queue, false);
  for (std::deque<std::string>::const_iterator part = queue.begin(); part != queue.end(); ++part)
  {
    if (part->empty() || *part == "." || *part == "..")
      return refuse("it is not a plain path inside the set's folder", EINVAL);
  }

  int hops = 0;    // links followed (and climbs above the folder)
  int made = 0;    // folders created (one per missing component, plus a race or two)
  int retries = 0; // components that changed between fstatat and openat

  // An absolute destination, ahead of what is left in `queue`: find where it enters the set's
  // folder. Each leading part of it is opened by path (the kernel follows links outside the
  // folder, read-only); the first that is the folder, or a folder below it, is where the walk
  // goes on, with the rest of the destination. 0 when it entered, else a refusal.
  std::function<int(std::string)> enter = [&](std::string destination) -> int
  {
    // Why a folder on the way could not be opened, if one could not: then the destination may
    // well come back in through it, and "leads out" would not be the reason.
    int blocked = 0;
    for (;;)
    {
      std::deque<std::string> parts;
      split(destination, parts, false);
      std::deque<std::string> clean;
      for (std::deque<std::string>::const_iterator part = parts.begin(); part != parts.end(); ++part)
        if (!part->empty())
          clean.push_back(*part);
      std::string prefix;
      for (size_t i = 0; i < clean.size(); i++)
      {
        prefix += "/" + clean[i];
        int fd = open(prefix.c_str(), O_SEARCH | O_DIRECTORY | O_CLOEXEC);
        if (fd < 0)
        {
          if (errno != ENOENT && errno != ENOTDIR)
            blocked = errno;
          continue;
        }
        // The folder itself, or one below it: climb with ".." looking for the root. Each level
        // climbed past is named as it is in its parent (its F_GETPATH leaf, checked there by
        // identity) and closed, to be reopened by name like any other level; only the folder
        // the walk goes on from, and a level that cannot be named, stay open.
        std::vector<Entry> levels; // from the folder reached, upward; the root not included
        int current = fd;
        bool inside = false;
        for (int up = 0; up < 256; up++)
        {
          struct stat st;
          if (fstat(current, &st) != 0)
          {
            blocked = errno;
            break;
          }
          if (isroot(st))
          {
            inside = true;
            break;
          }
          int parent = openat(current, "..", O_SEARCH | O_DIRECTORY | O_CLOEXEC);
          if (parent < 0)
          {
            blocked = errno;
            break;
          }
          struct stat pst;
          if (fstat(parent, &pst) != 0 || (pst.st_dev == st.st_dev && pst.st_ino == st.st_ino))
          {
            close(parent);
            break; // the top of the file system
          }
          std::string name;
          char here[PATH_MAX];
          if (fcntl(current, F_GETPATH, here) == 0)
          {
            const char *slash = strrchr(here, '/');
            name = slash != 0 ? slash + 1 : here;
            struct stat named;
            if (name.empty() || name == "." || name == ".." ||
                fstatat(parent, name.c_str(), &named, AT_SYMLINK_NOFOLLOW) != 0 ||
                named.st_dev != st.st_dev || named.st_ino != st.st_ino || !S_ISDIR(named.st_mode))
              name.clear();
          }
          const bool keep = name.empty() || levels.empty();
          levels.push_back(Entry{name, keep ? current : -1});
          if (!keep)
            close(current);
          current = parent;
        }
        close(current); // the root (held as containfd), or where the climb stopped
        if (!inside)
        {
          for (size_t c = 0; c < levels.size(); c++)
            if (levels[c].fd >= 0)
              close(levels[c].fd);
          continue;
        }
        walk.reset();
        for (size_t c = levels.size(); c-- > 0;)
          walk.e.push_back(levels[c]);
        walk.trim(held);
        for (size_t r = clean.size(); r-- > i + 1;)
          queue.push_front(clean[r]);
        return 0;
      }
      // Not through any folder of the set: the whole destination may be a link outside the
      // folder pointing back in.
      struct stat lst;
      if (!clean.empty() && lstat(destination.c_str(), &lst) == 0 && S_ISLNK(lst.st_mode))
      {
        if (++hops > 32)
          return refuse("too many symbolic links on the way", ELOOP);
        char target[PATH_MAX];
        ssize_t length = readlink(destination.c_str(), target, sizeof(target));
        if (length < 0 || (size_t)length >= sizeof(target))
          return refuse("a symbolic link on the way could not be read", length < 0 ? errno : ENAMETOOLONG);
        std::string next(target, (size_t)length);
        if (next.empty() || next[0] != '/')
        {
          std::string::size_type slash = destination.find_last_of('/');
          next = destination.substr(0, slash == std::string::npos ? 0 : slash) + "/" + next;
        }
        destination = next;
        continue;
      }
      if (blocked != 0)
        return refuse("a folder on the way could not be opened", blocked);
      return refuse("a symbolic link on the way leads out of the set's folder", 0);
    }
  };

  bool linkedfinal = false; // the last component came from a link at the end of the path
  leaf.clear();
  while (!queue.empty())
  {
    const std::string part = queue.front();
    queue.pop_front();
    const bool last = queue.empty();

    // Only a link's target can hold these.
    if (part.empty() || part == ".")
    {
      if (last)
        return refuse("a symbolic link on the way leads to a folder, not a file", EISDIR);
      continue;
    }
    if (part == "..")
    {
      if (walk.e.size() == 1)
      {
        // Above the set's folder: follow it only if it comes back in.
        if (++hops > 32)
          return refuse("too many symbolic links on the way", ELOOP);
        std::string parent = containreal.substr(0, containreal.find_last_of('/'));
        if (containreal.empty() || containreal == "/")
          return refuse("a symbolic link on the way leads out of the set's folder", 0);
        std::string rest = joined(queue);
        queue.clear();
        if (enter(parent + "/" + rest) != 0)
          return -1;
        continue;
      }
      if (walk.e.back().fd >= 0)
        close(walk.e.back().fd);
      walk.e.pop_back();
      if (last)
        return refuse("a symbolic link on the way leads to a folder, not a file", EISDIR);
      continue;
    }

    const int folder = walk.top(held);
    if (folder < 0)
    {
      int error = errno;
      if (plainerror(error))
        return absent(error);
      return refuse("a folder on the way could not be opened again", error);
    }
    if (last && !followfinal)
    {
      leaf = part;
      break;
    }

    struct stat st;
    if (fstatat(folder, part.c_str(), &st, AT_SYMLINK_NOFOLLOW) != 0)
    {
      int error = errno;
      if (error == ENOENT && linkedfinal)
        return refuse("it is a symbolic link to a file that does not exist", 0);
      if (error == ENOENT && last)
      {
        leaf = part;
        break;
      }
      if (error == ENOENT && create && ++made <= 4096)
      {
        if (mkdirat(folder, part.c_str(), S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH) != 0 && errno != EEXIST)
          return refuse("a folder on the way could not be created", errno);
        queue.push_front(part); // look at what is there now
        continue;
      }
      if (plainerror(error))
        return absent(error);
      return refuse("a component could not be examined", error);
    }

    if (S_ISLNK(st.st_mode))
    {
      if (++hops > 32)
        return refuse("too many symbolic links on the way", ELOOP);
      char target[PATH_MAX];
      ssize_t length = readlinkat(folder, part.c_str(), target, sizeof(target));
      if (length < 0)
        return refuse("a symbolic link on the way could not be read", errno);
      if ((size_t)length >= sizeof(target))
        return refuse("a symbolic link on the way is too long", ENAMETOOLONG);
      if (last)
        linkedfinal = true;
      std::string destination(target, (size_t)length);
      if (!destination.empty() && destination[0] == '/')
      {
        if (enter(destination) != 0)
          return -1;
      }
      else
      {
        split(destination, queue, true);
      }
      continue;
    }

    if (last)
    {
      leaf = part;
      break;
    }
    if (!S_ISDIR(st.st_mode))
      return absent(ENOTDIR); // as a plain path lookup would answer

    int next = openat(folder, part.c_str(), O_SEARCH | O_NOFOLLOW | O_CLOEXEC);
    if (next < 0)
    {
      int error = errno;
      if ((error == ELOOP || error == ENOTDIR) && ++retries <= 32)
      {
        queue.push_front(part); // changed since fstatat: look again
        continue;
      }
      if (plainerror(error))
        return absent(error);
      return refuse("a folder on the way could not be opened", error);
    }
    walk.e.push_back(Entry{part, next});
    walk.trim(held);
  }

  if (leaf.empty())
    return refuse("it does not name a file", EISDIR);

  int top = walk.top(held);
  if (top < 0)
    return refuse("a folder on the way could not be opened again", errno);
  int result = walk.e.size() == 1 ? dup(containfd) : top;
  if (result < 0)
    return refuse("the set's folder could not be opened", errno);
  if (walk.e.size() > 1)
    walk.e.back().fd = -1; // handed to the caller
  return result;
}

// MODERNPAR PATCH (see VENDORED.txt): whether `path` can be used beneath the set's folder, as
// a read would reach it; false only for a refusal (its reason in `reason`), true when it is
// there or simply absent.
bool DiskFile::CheckContained(const std::string &path, std::string &reason)
{
  std::string leaf;
  quietrefusal = true;
  int dirfd = ResolveContained(path, true, false, leaf);
  quietrefusal = false;
  if (dirfd >= 0)
  {
    close(dirfd);
    return true;
  }
  if (refusal.empty())
    return true;
  reason = refusal;
  return false;
}

// MODERNPAR PATCH (see VENDORED.txt): whether a repair could make `path` (missing now) beneath
// the set's folder: false, with the reason, for a refusal, for a name this volume cannot hold,
// and for something already there under the name that the run could not read. Looking a name up says so for one that is too long, or that exFAT will not take; APFS
// looks up a name that is not UTF-8 as absent and refuses it only when it is made, so such a
// name is made here with O_EXCL and removed again (only if it is still the file made).
bool DiskFile::CheckCreatable(const std::string &path, std::string &reason)
{
  auto unholdable = [](int error) { return error == ENAMETOOLONG || error == EILSEQ || error == EINVAL; };
  auto validutf8 = [](const std::string &text)
  {
    const unsigned char *s = (const unsigned char *)text.data();
    const size_t n = text.size();
    size_t i = 0;
    while (i < n)
    {
      const unsigned char c = s[i];
      size_t extra;
      unsigned int cp;
      if (c < 0x80) { extra = 0; cp = c; }
      else if ((c & 0xE0) == 0xC0) { extra = 1; cp = c & 0x1F; }
      else if ((c & 0xF0) == 0xE0) { extra = 2; cp = c & 0x0F; }
      else if ((c & 0xF8) == 0xF0) { extra = 3; cp = c & 0x07; }
      else return false;
      if (extra >= n - i)
        return extra == 0;
      for (size_t k = 1; k <= extra; k++)
      {
        if ((s[i + k] & 0xC0) != 0x80)
          return false;
        cp = (cp << 6) | (s[i + k] & 0x3F);
      }
      if ((extra == 1 && cp < 0x80) || (extra == 2 && cp < 0x800) || (extra == 3 && (cp < 0x10000 || cp > 0x10FFFF)) ||
          (cp >= 0xD800 && cp <= 0xDFFF))
        return false;
      i += extra + 1;
    }
    return true;
  };

  std::string leaf;
  quietrefusal = true;
  int dirfd = ResolveContained(path, false, false, leaf);
  int error = errno;
  quietrefusal = false;
  if (dirfd < 0)
  {
    if (!refusal.empty())
    {
      reason = refusal;
      return false;
    }
    if (unholdable(error))
    {
      reason = std::string("this volume cannot hold the name of a folder on the way (") + strerror(error) + ")";
      return false;
    }
    if (error == ENOTDIR)
    {
      reason = "something that is not a folder is in the way of a folder it goes in";
      return false;
    }
    if (error != ENOENT)
    {
      reason = std::string("a folder on the way could not be opened (") + strerror(error) + ")";
      return false;
    }
    return true; // a folder on the way is missing: the repair makes it
  }
  struct stat st;
  bool ok = true;
  if (fstatat(dirfd, leaf.c_str(), &st, AT_SYMLINK_NOFOLLOW) == 0)
  {
    // Something is there under the name that the run could not read as the member: making
    // the file would fail (it is never replaced), so the repair stops before it moves anything.
    ok = false;
    if (S_ISDIR(st.st_mode))
      reason = "a folder is already there under its name";
    else
    {
      int fd = openat(dirfd, leaf.c_str(), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
      int openerror = errno;
      if (fd >= 0)
        close(fd);
      reason = "a file is already there under its name";
      if (fd < 0)
        reason += std::string(" that cannot be read (") + strerror(openerror) + ")";
    }
  }
  else
  {
    error = errno;
    if (unholdable(error))
      ok = false;
    else if (error == ENOENT && !validutf8(leaf))
    {
      int fd = openat(dirfd, leaf.c_str(), O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR);
      if (fd < 0)
      {
        error = errno;
        ok = !unholdable(error);
      }
      else
      {
        struct stat made, now;
        if (fstat(fd, &made) == 0 && fstatat(dirfd, leaf.c_str(), &now, AT_SYMLINK_NOFOLLOW) == 0 &&
            made.st_dev == now.st_dev && made.st_ino == now.st_ino)
          unlinkat(dirfd, leaf.c_str(), 0);
        close(fd);
      }
    }
  }
  close(dirfd);
  if (!ok && reason.empty())
    reason = std::string("this volume cannot hold its name (") + strerror(error) + ")";
  return ok;
}

bool DiskFile::CreateParentDirectory(std::string _pathname)
{
  // do we have a path separator in the filename ?
  std::string::size_type where;
  if (std::string::npos != (where = _pathname.find_last_of(PATHSEP)) ||
      std::string::npos != (where = _pathname.find_last_of(ALTPATHSEP)))
  {
    std::string path = _pathname.substr(0, where);

    // Handle root path - if path is empty, the root already exists
    if (path.empty())
    {
      return true;
    }

    struct stat st;
    if (stat(path.c_str(), &st) == 0)
      return true; // let the caller deal with non-directories

    if (!DiskFile::CreateParentDirectory(path))
      return false;

    if (mkdir(path.c_str(), S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH))
    {
      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << "Could not create the " << path << " directory: " << strerror(errno) << std::endl;
      return false;
    }
  }
  return true;
}

// Create new file on disk and make sure that there is enough
// space on disk for it.
bool DiskFile::Create(std::string _filename, u64 _filesize)
{
  assert(file == 0);

  filename = _filename;
  filesize = _filesize;

  // MODERNPAR PATCH (see VENDORED.txt): a contained file's folders are made by the walk.
  if (containfd < 0 && !DiskFile::CreateParentDirectory(filename))
    return false;

  if (_filesize > (u64)MaxOffset)
  {
    std::lock_guard<std::mutex> lock(*serr_lock);
    *serr << "Requested file size for " << _filename << " is too large." << std::endl;
    return false;
  }

  // MODERNPAR PATCH (see VENDORED.txt): a contained file is created (and removed again if
  // that fails) relative to its folder's descriptor; a link at its own name is not followed.
  int dirfd = AT_FDCWD;
  std::string leaf = _filename;
  if (containfd >= 0)
  {
    dirfd = ResolveContained(_filename, false, true, leaf);
    if (dirfd < 0)
    {
      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << "Could not create " << _filename << ": " << (refusal.empty() ? std::string(strerror(errno)) : refusal) << std::endl;
      return false;
    }
  }
  struct ParentGuard
  {
    int fd;
    ~ParentGuard() { if (fd >= 0) close(fd); }
  } parent{dirfd};
  auto discard = [&]() { unlinkat(dirfd, leaf.c_str(), 0); };

  int fd = openat(dirfd, leaf.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH);
  if (fd < 0)
  {
    std::lock_guard<std::mutex> lock(*serr_lock);
    *serr << "Could not create " << _filename << ": " << strerror(errno) << std::endl;

    return false;
  }

  file = fdopen(fd, "wb");
  if (file == 0)
  {
    int savederrno = errno;
    close(fd);
    discard(); // MODERNPAR PATCH (see VENDORED.txt)
    errno = savederrno;

    std::lock_guard<std::mutex> lock(*serr_lock);
    *serr << "Could not create " << _filename << ": " << strerror(errno) << std::endl;

    return false;
  }

  if (_filesize > 0)
  {
    if (fseek(file, (OffsetType)_filesize-1, SEEK_SET))
    {
      {
        std::lock_guard<std::mutex> lock(*serr_lock);
        *serr << "Could not set end of file of " << _filename << ": " << strerror(errno) << std::endl;
      }

      fclose(file);
      file = 0;
      discard(); // MODERNPAR PATCH (see VENDORED.txt)
      return false;
    }

    if (1 != fwrite(&_filesize, 1, 1, file))
    {
      {
        std::lock_guard<std::mutex> lock(*serr_lock);
        *serr << "Could not set end of file of " << _filename << ": " << strerror(errno) << std::endl;
      }

      fclose(file);
      file = 0;
      discard(); // MODERNPAR PATCH (see VENDORED.txt)
      return false;
    }
  }

  offset = filesize;

  // MODERNPAR PATCH (see VENDORED.txt): remember which file this is, for Delete.
  created = true;
  createdknown = false;
  createdopen = true;
  NoteCreated();

  exists = true;
  return true;
}

// MODERNPAR PATCH (see VENDORED.txt): read the identity of the file Create made, through the
// descriptor Create opened (written out first, so the file has its size on disk).
void DiskFile::NoteCreated(void)
{
  if (!created || !createdopen || file == 0)
    return;
  fflush(file);
  struct stat st;
  if (fstat(fileno(file), &st) != 0)
    return;
  createdknown = true;
  createdempty = st.st_size == 0;
  createddev = (unsigned long long)st.st_dev;
  createdino = (unsigned long long)st.st_ino;
}

// Write some data to disk

bool DiskFile::Write(u64 _offset, const void *buffer, size_t length, LengthType maxlength)
{
  assert(file != 0);

  if (offset != _offset)
  {
    if (_offset > (u64)MaxOffset)
    {
        std::lock_guard<std::mutex> lock(*serr_lock);
        *serr << "Could not write " << (u64)length << " bytes to " << filename << " at offset " << _offset << std::endl;
      return false;
    }


    if (fseek(file, (OffsetType)_offset, SEEK_SET))
    {
      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << "Could not write " << (u64)length << " bytes to " << filename << " at offset " << _offset << ": " << strerror(errno) << std::endl;
      return false;
    }
    offset = _offset;
  }

  while (length > 0) {

    LengthType write;
    if (length > maxlength)
      write = maxlength;
    else
      write = length;

    LengthType wrote = fwrite(buffer, 1, write, file);
    if (wrote != write)
    {
      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << "Could not write " << (u64)length << " bytes to " << filename << " at offset " << _offset << ": " << strerror(errno) << std::endl;
      return false;
    }

    offset += wrote;
    length -= wrote;
    buffer = ((char *) buffer) + wrote;

    if (filesize < offset)
    {
      filesize = offset;
    }
  }

  return true;
}

// Open the file

bool DiskFile::Open(const std::string &_filename, u64 _filesize)
{
  assert(file == 0);

  filename = _filename;
  filesize = _filesize;

  if (_filesize > (u64)MaxOffset)
  {
    std::lock_guard<std::mutex> lock(*serr_lock);
    *serr << "File size for " << _filename << " is too large." << std::endl;
    return false;
  }

  if (containfd < 0)
  {
    file = fopen(filename.c_str(), "rb");
  }
  else
  {
    // MODERNPAR PATCH (see VENDORED.txt): reached by the contained walk, the file's own name
    // included; a link swapped in between the walk and the open is walked again. A refusal
    // (as opposed to a file that is not there) is remembered: see OpenRefused.
    openrefused = false;
    for (int attempt = 0; attempt < 8 && file == 0; attempt++)
    {
      std::string leaf;
      int dirfd = ResolveContained(filename, true, false, leaf);
      if (dirfd < 0)
      {
        openrefused = !refusal.empty();
        return false;
      }
      int fd = openat(dirfd, leaf.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
      int savederrno = errno;
      close(dirfd);
      if (fd < 0)
      {
        if (savederrno == ELOOP)
          continue;
        if (savederrno == EMFILE || savederrno == ENFILE || savederrno == EIO)
        {
          refusal = std::string("it could not be opened (") + strerror(savederrno) + ")";
          openrefused = true;
          std::lock_guard<std::mutex> lock(*serr_lock);
          *serr << "Refusing to use " << filename << ": " << refusal << std::endl;
        }
        return false;
      }
      struct stat st;
      if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode))
        filesize = (u64)st.st_size;
      file = fdopen(fd, "rb");
      if (file == 0)
      {
        close(fd);
        return false;
      }
    }
  }
  if (file == 0)
  {
    return false;
  }

  offset = 0;
  exists = true;

  return true;
}

// Read some data from disk

bool DiskFile::Read(u64 _offset, void *buffer, size_t length, LengthType maxlength)
{
  assert(file != 0);

  if (offset != _offset)
  {
    if (_offset > (u64)MaxOffset)
    {
      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << "Could not read " << (u64)length << " bytes from " << filename << " at offset " << _offset << std::endl;
      return false;
    }


    if (fseek(file, (OffsetType)_offset, SEEK_SET))
    {
      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << "Could not read " << (u64)length << " bytes from " << filename << " at offset " << _offset << ": " << strerror(errno) << std::endl;
      return false;
    }
    offset = _offset;
  }


  while (length > 0) {

    LengthType want;
    if (length > maxlength)
      want = maxlength;
    else
      want = length;

    LengthType got = fread(buffer, 1, want, file);
    if (got != want)
    {
      // NOTE: This can happen on error or when hitting the end-of-file.

      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << "Could not read " << (u64)length << " bytes from " << filename << " at offset " << _offset << ": " << strerror(errno) << std::endl;
      return false;
    }

    offset += got;
    length -= got;
    buffer = ((char *) buffer) + got;

    // Write() updates filesize.  Should we do that here too?
  }

  return true;
}

void DiskFile::Close(void)
{
  if (file != 0)
  {
    NoteCreated(); // MODERNPAR PATCH (see VENDORED.txt)
    createdopen = false;
    fclose(file);
    file = 0;
  }
}

// Attempt to get the full pathname of the file
std::string DiskFile::GetCanonicalPathname(std::string filename)
{
  // Is the supplied path already an absolute one
  if (filename.size() == 0 || filename[0] == '/')
    return filename;

  // Get the current directory
#ifdef PATH_MAX
  char curdir[PATH_MAX];
  if (0 == getcwd(curdir, sizeof(curdir)))
#else
  // Avoid unconditional use of PATH_MAX (not defined on hurd)
  char *curdir = get_current_dir_name();
  if (curdir == NULL)
#endif
  {
    return filename;
  }


  // Allocate a work buffer and copy the resulting full path into it.
  char *work = new char[strlen(curdir) + filename.size() + 2];
  strcpy(work, curdir);
#ifndef PATH_MAX
  free(curdir);
#endif
  if (work[strlen(work)-1] != '/')
    strcat(work, "/");
  strcat(work, filename.c_str());

  char *in = work;
  char *out = work;

  while (*in)
  {
    if (*in == '/')
    {
      if (in[1] == '.' && in[2] == '/')
      {
        // skip the input past /./
        in += 2;
      }
      else if (in[1] == '.' && in[2] == '.' && in[3] == '/')
      {
        // backtrack the output if /../ was found on the input
        in += 3;
        if (out > work)
        {
          do
          {
            out--;
          } while (out > work && *out != '/');
        }
      }
      else
      {
        *out++ = *in++;
      }
    }
    else
    {
      *out++ = *in++;
    }
  }
  *out = 0;

  std::string result = work;
  delete [] work;

  return result;
}

std::unique_ptr< std::list<std::string> > DiskFile::FindFiles(std::string path, std::string wildcard, bool recursive)
{
  // check path, if not ending with path separator, add one
  char pathend = *path.rbegin();
  if (pathend != '/')
  {
    path += '/';
  }
  std::list<std::string> *matches = new std::list<std::string>;

  std::string::size_type where;

  if ((where = wildcard.find_first_of('*')) != std::string::npos ||
      (where = wildcard.find_first_of('?')) != std::string::npos)
  {
    std::string front = wildcard.substr(0, where);
    bool multiple = wildcard[where] == '*';
    std::string back = wildcard.substr(where+1);

    DIR *dirp = opendir(path.c_str());
    if (dirp != 0)
    {
      struct dirent *d;
      while ((d = readdir(dirp)) != 0)
      {
        std::string name = d->d_name;

        if (name == "." || name == "..")
          continue;

        if (multiple)
        {
          if (name.size() >= wildcard.size() &&
              name.substr(0, where) == front &&
              name.substr(name.size()-back.size()) == back)
          {
            struct stat st;
            std::string fn = path + name;
            if (lstat(fn.c_str(), &st) == 0)
            {
              if (S_ISDIR(st.st_mode) &&
                  recursive == true)
              {

                std::string nwwildcard="*";
                std::unique_ptr< std::list<std::string> > dirmatches(
							 DiskFile::FindFiles(fn, nwwildcard, true)
							 );
                matches->splice(matches->end(), *dirmatches);
              }
              else if (S_ISREG(st.st_mode))
              {
                matches->push_back(path + name);
              }
            }
          }
        }
        else
        {
          if (name.size() == wildcard.size())
          {
            std::string::const_iterator pw = wildcard.begin();
            std::string::const_iterator pn = name.begin();
            while (pw != wildcard.end())
            {
              if (*pw != '?' && *pw != *pn)
                break;
              ++pw;
              ++pn;
            }

            if (pw == wildcard.end())
            {
              struct stat st;
              std::string fn = path + name;
              if (lstat(fn.c_str(), &st) == 0)
              {
                if (S_ISDIR(st.st_mode) &&
                    recursive == true)
                {

                  std::string nwwildcard="*";
		  std::unique_ptr< std::list<std::string> > dirmatches(
							   DiskFile::FindFiles(fn, nwwildcard, true)
							   );

                  matches->splice(matches->end(), *dirmatches);
                }
                else if (S_ISREG(st.st_mode))
                {
                  matches->push_back(path + name);
                }
              }
            }
          }
        }

      }
      closedir(dirp);
    }
  }
  else
  {
    struct stat st;
    std::string fn = path + wildcard;
    if (lstat(fn.c_str(), &st) == 0)
    {
      if (S_ISDIR(st.st_mode) &&
          recursive == true)
      {
        std::string nwwildcard="*";
	std::unique_ptr< std::list<std::string> > dirmatches(
						 DiskFile::FindFiles(fn, nwwildcard, true)
						 );

        matches->splice(matches->end(), *dirmatches);
      }
      else if (S_ISREG(st.st_mode))
      {
        matches->push_back(path + wildcard);
      }
    }
  }

  return std::unique_ptr< std::list<std::string> >(matches);
}

u64 DiskFile::GetFileSize(std::string filename)
{
  struct stat st;
  if ((0 == stat(filename.c_str(), &st)) && (0 != (st.st_mode & S_IFREG)))
  {
    return st.st_size;
  }
  else
  {
    return 0;
  }
}

bool DiskFile::FileExists(std::string filename)
{
  struct stat st;
  return ((0 == stat(filename.c_str(), &st)) && (0 != (st.st_mode & S_IFREG)));
}
/////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#endif

bool DiskFile::Open(void)
{
  std::string _filename = filename;

  return Open(_filename);
}

bool DiskFile::Open(const std::string &_filename)
{
  return Open(_filename, GetFileSize(_filename));
}

// Delete the file

bool DiskFile::Delete(void)
{
#ifdef _WIN32
  assert(hFile == INVALID_HANDLE_VALUE);

  std::wstring wfilename = utf8::Utf8ToWide(filename);
  if (filename.size() > 0 && ::DeleteFileW(wfilename.c_str()))
  {
    exists = false;
    return true;
  }
#else
  assert(file == 0);

  bool deleted = false;
  if (filename.size() > 0 && containfd < 0)
  {
    deleted = 0 == unlink(filename.c_str());
  }
  else if (filename.size() > 0)
  {
    // MODERNPAR PATCH (see VENDORED.txt): the entry itself, reached by the contained walk;
    // a file this run made is removed only while it is still that file, so a folder swapped
    // for a link meanwhile cannot point the removal at another file of the same name.
    std::string leaf;
    int dirfd = ResolveContained(filename, false, false, leaf);
    if (dirfd >= 0)
    {
      // An empty file keeps no stable inode on exFAT and FAT, so one this run made empty is
      // matched by being an empty regular file on the same device.
      std::string why;
      struct stat st;
      if (created && !createdknown)
        why = "what it was could not be read when it was made";
      else if (created && fstatat(dirfd, leaf.c_str(), &st, AT_SYMLINK_NOFOLLOW) != 0)
      {
        if (errno != ENOENT)
          why = std::string("it could not be examined (") + strerror(errno) + ")";
      }
      else if (created &&
               ((unsigned long long)st.st_dev != createddev ||
                ((unsigned long long)st.st_ino != createdino &&
                 !(createdempty && S_ISREG(st.st_mode) && st.st_size == 0))))
        why = "it is no longer the file this run made";
      if (!why.empty())
      {
        close(dirfd);
        std::lock_guard<std::mutex> lock(*serr_lock);
        *serr << "Cannot delete " << filename << ": " << why << std::endl;
        return false;
      }
      deleted = 0 == unlinkat(dirfd, leaf.c_str(), 0);
      close(dirfd);
    }
  }
  if (deleted)
  {
    exists = false;
    return true;
  }
#endif
  else
  {
    std::lock_guard<std::mutex> lock(*serr_lock);
    *serr << "Cannot delete " << filename << std::endl;

    return false;
  }
}

//std::string DiskFile::GetPathFromFilename(std::string filename)
//{
//  std::string::size_type where;
//
//  if (std::string::npos != (where = filename.find_last_of('/')) ||
//      std::string::npos != (where = filename.find_last_of('\\')))
//  {
//    return filename.substr(0, where+1);
//  }
//  else
//  {
//    return "." PATHSEP;
//  }
//}

void DiskFile::SplitFilename(std::string filename, std::string &path, std::string &name)
{
  std::string::size_type where;

  if (std::string::npos != (where = filename.find_last_of(PATHSEP)) ||
      std::string::npos != (where = filename.find_last_of(ALTPATHSEP)))
  {
    path = filename.substr(0, where+1);
    name = filename.substr(where+1);
  }
  else
  {
    path = "." PATHSEP;
    name = filename;
  }
}

void DiskFile::SplitRelativeFilename(std::string filename, std::string basepath, std::string &name)
{
  name = filename;
  name.erase(0, basepath.length());
}

#ifdef _WIN32
bool DiskFile::Rename(void)
{
  u32 index = 0;
  std::string newname;
  std::wstring wnewname;
  struct _stati64 st;

  do
  {
    // Build the new filename with index suffix
    newname = filename + "." + std::to_string(++index);

    // Check path length against maximum
    if (newname.length() > _MAX_PATH)
    {
      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << filename << " pathlength is more than " << _MAX_PATH << "." << std::endl;
      return false;
    }

    wnewname = utf8::Utf8ToWide(newname);

    // Check if file exists using wide-character stat
  } while (_wstati64(wnewname.c_str(), &st) == 0);

  return Rename(newname);
}
#else
bool DiskFile::Rename(void)
{
  // MODERNPAR PATCH (see VENDORED.txt): a contained file is moved aside in its own folder,
  // probing names without following links and never replacing an entry that is there.
  if (containfd >= 0)
  {
    std::string leaf;
    int dirfd = ResolveContained(filename, false, false, leaf);
    if (dirfd < 0)
    {
      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << filename << " cannot be renamed: " << strerror(errno) << std::endl;
      return false;
    }
    for (u32 index = 1; index != 0; index++)
    {
      std::string suffix = "." + std::to_string(index);
      if ((filename + suffix).length() > _MAX_PATH)
      {
        close(dirfd);
        std::lock_guard<std::mutex> lock(*serr_lock);
        *serr << filename << " pathlength is more than " << _MAX_PATH << "." << std::endl;
        return false;
      }
      if (reservednames != 0 && reservednames->count(FoldName(filename + suffix)) != 0)
        continue;
      struct stat st;
      if (fstatat(dirfd, (leaf + suffix).c_str(), &st, AT_SYMLINK_NOFOLLOW) == 0)
        continue;
      int moved = modernpar_exclusive_rename(dirfd, leaf.c_str(), dirfd, (leaf + suffix).c_str(), RENAME_EXCL);
      if (moved != 0 && (errno == ENOTSUP || errno == EINVAL))
      {
        // The volume cannot rename exclusively (exFAT, FAT, SMB and others): the name was just
        // found free without following links, so rename plainly, as upstream does.
        moved = renameat(dirfd, leaf.c_str(), dirfd, (leaf + suffix).c_str());
      }
      if (moved == 0)
      {
        close(dirfd);
        filename += suffix;
        return true;
      }
      if (errno != EEXIST)
        break;
    }
    int savederrno = errno;
    close(dirfd);
    std::lock_guard<std::mutex> lock(*serr_lock);
    *serr << filename << " cannot be renamed: " << strerror(savederrno) << std::endl;
    return false;
  }

  u32 index = 0;
  std::string newname;
  struct stat st;

  do
  {
    // Build the new filename with index suffix
    newname = filename + "." + std::to_string(++index);

    // Check path length against maximum
    if (newname.length() > _MAX_PATH)
    {
      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << filename << " pathlength is more than " << _MAX_PATH << "." << std::endl;
      return false;
    }
  } while (stat(newname.c_str(), &st) == 0 ||
           (reservednames != 0 && reservednames->count(FoldName(newname)) != 0));

  return Rename(newname);
}

// MODERNPAR PATCH (see VENDORED.txt): ASCII lower case, so a reserved name is also skipped in
// another case (a case-insensitive volume holds both as one file); skipping more is harmless.
std::string DiskFile::FoldName(const std::string &name)
{
  std::string folded = name;
  for (char &c : folded)
    if (c >= 'A' && c <= 'Z')
      c = (char)(c - 'A' + 'a');
  return folded;
}
#endif

#ifdef _WIN32
std::string DiskFile::ErrorMessage(DWORD error)
{
  std::string result;

  LPVOID lpMsgBuf;
  if (::FormatMessageW(FORMAT_MESSAGE_ALLOCATE_BUFFER | FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
                       NULL,
                       error,
                       MAKELANGID(LANG_NEUTRAL, SUBLANG_DEFAULT),
                       (LPWSTR)&lpMsgBuf,
                       0,
                       NULL))
  {
    result = utf8::WideToUtf8((wchar_t*)lpMsgBuf);
    LocalFree(lpMsgBuf);
  }
  else
  {
    char message[40];
    snprintf(message, sizeof(message), "Unknown error code (%lu)", error);
    result = message;
  }

  return result;
}

bool DiskFile::Rename(std::string _filename)
{
  assert(hFile == INVALID_HANDLE_VALUE);

  std::wstring wfilename = utf8::Utf8ToWide(filename);
  std::wstring _wfilename = utf8::Utf8ToWide(_filename);

  if (::MoveFileW(wfilename.c_str(), _wfilename.c_str()))
  {
    filename.swap(_filename);

    return true;
  }

  std::lock_guard<std::mutex> lock(*serr_lock);
  *serr << filename << " cannot be renamed to " << _filename << std::endl;

  return false;
}
#else
bool DiskFile::Rename(std::string _filename)
{
  assert(file == 0);

  bool renamed = false;
  if (containfd < 0)
  {
    renamed = ::rename(filename.c_str(), _filename.c_str()) == 0;
  }
  else
  {
    // MODERNPAR PATCH (see VENDORED.txt): both names are entries reached by the contained walk
    // (a file found outside the folder is moved in by its path).
    std::string toleaf, fromleaf = filename;
    int todir = ResolveContained(_filename, false, false, toleaf);
    int fromdir = AT_FDCWD;
    if (todir >= 0 && filename.size() > containroot.size() && filename.compare(0, containroot.size(), containroot) == 0)
      fromdir = ResolveContained(filename, false, false, fromleaf);
    // Never replace what is at the new name: the exclusive rename, or, on a volume that
    // cannot rename exclusively, a no-follow probe and then a plain rename (as Rename(void)).
    int savederrno = 0;
    if (todir >= 0 && fromdir != -1)
    {
      int moved = modernpar_exclusive_rename(fromdir, fromleaf.c_str(), todir, toleaf.c_str(), RENAME_EXCL);
      if (moved != 0 && (errno == ENOTSUP || errno == EINVAL))
      {
        struct stat st;
        if (fstatat(todir, toleaf.c_str(), &st, AT_SYMLINK_NOFOLLOW) == 0)
        {
          moved = -1;
          errno = EEXIST;
        }
        else
          moved = renameat(fromdir, fromleaf.c_str(), todir, toleaf.c_str());
      }
      renamed = moved == 0;
      savederrno = errno;
    }
    if (todir >= 0)
      close(todir);
    if (fromdir >= 0)
      close(fromdir);
    if (!renamed && savederrno != 0)
    {
      std::lock_guard<std::mutex> lock(*serr_lock);
      *serr << filename << " cannot be renamed to " << _filename << ": " << strerror(savederrno) << std::endl;
      return false;
    }
  }
  if (renamed)
  {
    filename.swap(_filename);

    return true;
  }

  std::lock_guard<std::mutex> lock(*serr_lock);
  *serr << filename << " cannot be renamed to " << _filename << std::endl;

  return false;
}
#endif

DiskFileMap::DiskFileMap(void)
{
}

DiskFileMap::~DiskFileMap(void)
{
  std::map<std::string, DiskFile*>::iterator fi = diskfilemap.begin();
  while (fi != diskfilemap.end())
  {
    delete (*fi).second;

    ++fi;
  }
}

bool DiskFileMap::Insert(DiskFile *diskfile)
{
  std::string filename = diskfile->FileName();
  assert(filename.length() != 0);

  std::pair<std::map<std::string,DiskFile*>::const_iterator,bool> location = diskfilemap.insert(std::pair<std::string,DiskFile*>(filename, diskfile));

  return location.second;
}

void DiskFileMap::Remove(DiskFile *diskfile)
{
  std::string filename = diskfile->FileName();
  assert(filename.length() != 0);

  diskfilemap.erase(filename);
}

DiskFile* DiskFileMap::Find(std::string filename) const
{
  assert(filename.length() != 0);

  std::map<std::string, DiskFile*>::const_iterator f = diskfilemap.find(filename);

  return (f != diskfilemap.end()) ?  f->second : 0;
}


FileSizeCache::FileSizeCache()
{
}

u64 FileSizeCache::get(const std::string &filename) {
  std::map<std::string, u64>::const_iterator f = cache.find(filename);
  if (f != cache.end())
    return f->second;

  // go to disk
  u64 filesize = DiskFile::GetFileSize(filename);

  cache.insert(std::pair<std::string,u64>(filename, filesize));
  //  std::pair<std::map<std::string,u64>::const_iterator,bool> location = cache.insert(std::pair<std::string,u64>(filename, filesize));
  //  if (!location.second) {
  //    throw exception?
  //  }
  return filesize;
}
