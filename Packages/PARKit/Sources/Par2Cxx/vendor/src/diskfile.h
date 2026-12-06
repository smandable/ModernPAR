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

#ifndef __DISKFILE_H__
#define __DISKFILE_H__


// MAX_LENGTH is the maximum read/write size.  It can be OS-dependant.
// The "& ~7" is to make it 8-byte aligned.
// LengthType is the type required for the read/write by the OS.
#ifdef _WIN32
#define MAX_LENGTH (0xffffffffUL & ~7)
#define LengthType DWORD
#else // !_WIN32
#define MAX_LENGTH (0xffffffffUL & ~7)
#define LengthType size_t
#endif


#include <list>
#include <map>
#include <set>
#include <vector>
#include <memory>
#include <mutex>

// A disk file can be any type of file that par2cmdline needs
// to read or write data from or to.

class DiskFile
{
public:
  DiskFile(std::ostream &sout, std::ostream &serr, std::mutex &serr_lock);
  ~DiskFile(void);

  // Ensures the specified path's parent directory exists
  bool CreateParentDirectory(std::string pathname);

  // Create a file and set its length
  bool Create(std::string filename, u64 filesize);

  // Write some data to the file
  // maxlength should be the default value, except during testing.
  bool Write(u64 offset, const void *buffer, size_t length,
	     LengthType maxlength = MAX_LENGTH);

  // Open the file
  bool Open(void);
  bool Open(const std::string &filename);
  bool Open(const std::string &filename, u64 filesize);

  // Check to see if the file is open
#ifdef _WIN32
  bool IsOpen(void) const {return hFile != INVALID_HANDLE_VALUE;}
#else
  bool IsOpen(void) const {return file != 0;}
#endif

  // Read some data from the file
  // maxlength should be the default value, except during testing.
  bool Read(u64 offset, void *buffer, size_t length,
	    LengthType maxlength = MAX_LENGTH);

  // Close the file
  void Close(void);

  // Get the size of the file
  u64 FileSize(void) const {return filesize;}

  // Get the name of the file
  std::string FileName(void) const {return filename;}

  // Does the file exist
  bool Exists(void) const {return exists;}

  // Rename the file
  bool Rename(void); // Pick a filename automatically
  bool Rename(std::string filename);
  // MODERNPAR PATCH (see VENDORED.txt): names Rename(void) must not pick, folded to lower case
  // (every target of the set, which the run may fill later); null for none.
  void ReserveNames(const std::set<std::string> *names) { reservednames = names; }
  static std::string FoldName(const std::string &name);

  // Delete the file
  bool Delete(void);

  // MODERNPAR PATCH (see VENDORED.txt): keep this file's operations beneath a folder. `root`
  // is the folder's path as the engine spells it (ending in the separator), `rootfd` a
  // descriptor for it opened once for the run (not owned), `rootreal` its resolved path.
  // Open, Create, Rename and Delete then reach the file by walking down from `rootfd` one
  // component at a time: a symbolic link is followed only while it stays beneath the folder
  // (an absolute one only under `rootreal`), anything that leads out is refused, Create makes
  // missing folders with mkdirat, and Rename/Delete act on the entry itself. POSIX builds only.
  void ContainUnder(const std::string &root, int rootfd, const std::string &rootreal)
  {
    containroot = root;
    containfd = rootfd;
    containreal = rootreal;
  }
#ifndef _WIN32
  // MODERNPAR PATCH (see VENDORED.txt): false (with the reason) when the contained walk refuses
  // `path` for a read; true when it is there or simply absent.
  bool CheckContained(const std::string &path, std::string &reason);
  // MODERNPAR PATCH (see VENDORED.txt): false (with the reason) when a repair could not make
  // the missing file `path`: refused by the walk, or a name this volume cannot hold.
  bool CheckCreatable(const std::string &path, std::string &reason);
#endif
  // MODERNPAR PATCH (see VENDORED.txt): the last Open failed because the contained walk refused
  // the file (its reason in Refusal()), not because it is not there.
  bool OpenRefused(void) const { return openrefused; }
  const std::string &Refusal(void) const { return refusal; }

public:
  static std::string GetCanonicalPathname(std::string filename);

  static void SplitFilename(std::string filename, std::string &path, std::string &name);
  static void SplitRelativeFilename(std::string filename, std::string basepath, std::string &name);
  static std::string SplitRelativeFilename(const std::string& filename, const std::string& basepath)
  {
    std::string ret;
    SplitRelativeFilename(filename, basepath, ret);
    return ret;
  }

  static bool FileExists(std::string filename);
  static u64 GetFileSize(std::string filename);

  // Search the specified path for files which match the specified wildcard
  // and return their names in a list.
  static std::unique_ptr< std::list<std::string> > FindFiles(std::string path, std::string wildcard, bool recursive);

protected:
  // NOTE: These are pointers so that the operator= works correctly.
  // The references used elsewhere cannot be reassigned.
  // (Operator= is needed when vectors are resized.)
  std::ostream *sout; // stream for output (for commandline, this is cout)
  std::ostream *serr; // stream for errors (for commandline, this is cerr)
  std::mutex *serr_lock;

  std::string filename;
  u64    filesize;

  // MODERNPAR PATCH (see VENDORED.txt): see ContainUnder; containfd < 0 = upstream behavior.
  std::string containroot;
  int containfd = -1;
  std::string containreal;
  std::string refusal;       // why the last contained walk refused, empty if it did not
  bool quietrefusal = false; // keep the refusal off serr (the caller reports it)
  bool openrefused = false;
  const std::set<std::string> *reservednames = 0;
  // The device and inode of the file Create made, so Delete removes only that file. Read once
  // the file has its size and again as Create's descriptor closes: exFAT and FAT give an empty
  // file a placeholder inode that changes when it gets data.
  bool created = false;      // Create made this file
  bool createdknown = false; // and its identity below could be read
  bool createdempty = false; // it had no data when last read (its inode may be a placeholder)
  bool createdopen = false;  // `file` is still the descriptor Create opened
  unsigned long long createddev = 0, createdino = 0;
  void NoteCreated(void);
#ifndef _WIN32
  int ResolveContained(const std::string &path, bool followfinal, bool create, std::string &leaf);
#endif

  // OS file handle
#ifdef _WIN32
  HANDLE hFile;
#else
  FILE *file;
#endif

  // Current offset within the file
  u64    offset;

  // Does the file exist
  bool   exists;

protected:
#ifdef _WIN32
  static std::string ErrorMessage(DWORD error);
#endif
};

// This class keeps track of which DiskFile objects exist
// and which file on disk they are associated with.
// It is used to avoid a file being processed twice.
class DiskFileMap
{
public:
  DiskFileMap(void);
  ~DiskFileMap(void);

  bool Insert(DiskFile *diskfile);
  void Remove(DiskFile *diskfile);
  DiskFile* Find(std::string filename) const;

protected:
  std::map<std::string, DiskFile*>    diskfilemap;             // Map from filename to DiskFile
};

class FileSizeCache
{
public:
  FileSizeCache();
  u64 get(const std::string &filename);
protected:
  std::map<std::string, u64> cache;
};

#endif // __DISKFILE_H__
