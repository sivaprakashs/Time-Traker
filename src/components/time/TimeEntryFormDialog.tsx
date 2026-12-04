import React, { useEffect, useMemo, useState } from 'react';
import { Loader2 } from 'lucide-react';
import { useToast } from '@/components/ui/toast';
import { createManualTimeEntry, updateTimeEntry } from '@/services/api';
import { getISTDateString, utcIsoToISTTimeInput } from '@/lib/timezone';
import { Button } from '@/components/ui/button';
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from '@/components/ui/select';
import type { Project, Task, TimeEntryWithRelations } from '@/types/database';

const NONE_TASK_VALUE = '__none__';

interface TimeEntryFormDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  projects: Project[];
  tasks: Task[];
  /** Target user_id when creating a new manual entry */
  targetUserId: string;
  /** Optional display label when Admin creates/edits for an employee */
  targetUserLabel?: string;
  /** When provided, edits this entry instead of creating a new one */
  editingEntry?: TimeEntryWithRelations | null;
  onSaved: () => Promise<void> | void;
}

export function TimeEntryFormDialog({
  open,
  onOpenChange,
  projects,
  tasks,
  targetUserId,
  targetUserLabel,
  editingEntry = null,
  onSaved,
}: TimeEntryFormDialogProps) {
  const { toast } = useToast();

  const [projectId, setProjectId] = useState('');
  const [taskId, setTaskId] = useState(NONE_TASK_VALUE);
  const [workDate, setWorkDate] = useState(getISTDateString());
  const [startTime, setStartTime] = useState('09:30');
  const [endTime, setEndTime] = useState('11:00');
  const [description, setDescription] = useState('');
  const [saving, setSaving] = useState(false);

  const selectableProjects = useMemo(() => {
    if (!editingEntry) {
      return projects.filter((p) => p.status === 'active');
    }
    return projects.filter((p) => p.status === 'active' || p.id === editingEntry.project_id);
  }, [editingEntry, projects]);

  useEffect(() => {
    if (!open) return;
    if (editingEntry) {
      setProjectId(editingEntry.project_id ?? '');
      setTaskId(editingEntry.task_id ?? NONE_TASK_VALUE);
      setWorkDate(editingEntry.work_date);
      setStartTime(utcIsoToISTTimeInput(editingEntry.started_at) || '09:30');
      setEndTime(utcIsoToISTTimeInput(editingEntry.ended_at) || '10:30');
      setDescription(editingEntry.description || '');
    } else {
      const firstActive = selectableProjects[0]?.id ?? '';
      setProjectId(firstActive);
      setTaskId(NONE_TASK_VALUE);
      setWorkDate(getISTDateString());
      setStartTime('09:30');
      setEndTime('11:00');
      setDescription('');
    }
  }, [editingEntry, open, selectableProjects]);

  const availableTasks = useMemo(
    () => tasks.filter((t) => t.project_id === projectId),
    [projectId, tasks],
  );

  const isCompletedTimer = Boolean(editingEntry && editingEntry.entry_type === 'timer');

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!projectId) return;
    setSaving(true);
    try {
      if (editingEntry) {
        await updateTimeEntry(editingEntry.id, {
          project_id: projectId,
          task_id: taskId === NONE_TASK_VALUE ? null : taskId,
          description,
          ...(isCompletedTimer
            ? {}
            : {
                work_date: workDate,
                start_time: startTime,
                end_time: endTime,
              }),
        });
        toast({ title: 'Time entry updated', variant: 'success' });
      } else {
        await createManualTimeEntry({
          user_id: targetUserId,
          project_id: projectId,
          task_id: taskId === NONE_TASK_VALUE ? null : taskId,
          description,
          work_date: workDate,
          start_time: startTime,
          end_time: endTime,
        });
        toast({ title: 'Manual time entry added', variant: 'success' });
      }
      onOpenChange(false);
      await onSaved();
    } catch (err) {
      toast({
        title: editingEntry ? 'Update failed' : 'Could not add entry',
        description: err instanceof Error ? err.message : 'Invalid entry details',
        variant: 'error',
      });
    } finally {
      setSaving(false);
    }
  };

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>{editingEntry ? 'Edit Time Entry' : 'Add Manual Time Entry'}</DialogTitle>
          <DialogDescription>
            {targetUserLabel
              ? `${editingEntry ? 'Update' : 'Log'} IST working hours for ${targetUserLabel}.`
              : `${editingEntry ? 'Update' : 'Log'} completed work with exact IST start and end times.`}
          </DialogDescription>
        </DialogHeader>

        <form onSubmit={handleSubmit} className="space-y-4">
          <div className="space-y-1.5">
            <Label>Project</Label>
            <Select
              value={projectId}
              onValueChange={(val) => {
                setProjectId(val);
                setTaskId(NONE_TASK_VALUE);
              }}
            >
              <SelectTrigger>
                <SelectValue placeholder="Select project" />
              </SelectTrigger>
              <SelectContent>
                {selectableProjects.map((p) => (
                  <SelectItem key={p.id} value={p.id}>
                    {p.name}
                  </SelectItem>
                ))}
              </SelectContent>
            </Select>
          </div>

          <div className="space-y-1.5">
            <Label>Task (Optional)</Label>
            <Select value={taskId} onValueChange={setTaskId}>
              <SelectTrigger>
                <SelectValue placeholder="Select task" />
              </SelectTrigger>
              <SelectContent>
                <SelectItem value={NONE_TASK_VALUE}>No specific task</SelectItem>
                {availableTasks.map((t) => (
                  <SelectItem key={t.id} value={t.id}>
                    {t.title}
                  </SelectItem>
                ))}
              </SelectContent>
            </Select>
          </div>

          <div className="grid gap-3 sm:grid-cols-3">
            <div className="space-y-1.5">
              <Label htmlFor="entryWorkDate">Work Date (IST)</Label>
              <Input
                id="entryWorkDate"
                type="date"
                required={!isCompletedTimer}
                disabled={isCompletedTimer}
                value={workDate}
                onChange={(e) => setWorkDate(e.target.value)}
              />
            </div>
            <div className="space-y-1.5">
              <Label htmlFor="entryStartTime">Start Time</Label>
              <Input
                id="entryStartTime"
                type="time"
                required={!isCompletedTimer}
                disabled={isCompletedTimer}
                value={startTime}
                onChange={(e) => setStartTime(e.target.value)}
              />
            </div>
            <div className="space-y-1.5">
              <Label htmlFor="entryEndTime">End Time</Label>
              <Input
                id="entryEndTime"
                type="time"
                required={!isCompletedTimer}
                disabled={isCompletedTimer}
                value={endTime}
                onChange={(e) => setEndTime(e.target.value)}
              />
            </div>
          </div>
          {isCompletedTimer && (
            <p className="text-xs text-muted-foreground">
              Timestamps and duration are server-calculated for timer entries and cannot be modified.
            </p>
          )}

          <div className="space-y-1.5">
            <Label htmlFor="entryDesc">Work Description</Label>
            <Input
              id="entryDesc"
              placeholder="Implemented API endpoints and unit tests"
              value={description}
              onChange={(e) => setDescription(e.target.value)}
            />
          </div>

          <DialogFooter>
            <Button type="button" variant="outline" onClick={() => onOpenChange(false)}>
              Cancel
            </Button>
            <Button type="submit" disabled={saving || !projectId}>
              {saving && <Loader2 className="h-4 w-4 animate-spin" />}
              {editingEntry ? 'Save Changes' : 'Save Entry'}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
